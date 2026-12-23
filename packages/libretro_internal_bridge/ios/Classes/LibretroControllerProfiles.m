#import "LibretroControllerProfiles.h"

#import "LibretroInputMap.h"

static NSString *const kProfilePspStandard = @"psp_standard";
static NSString *const kProfilePspShooter = @"psp_shooter_face_camera";
static NSString *const kProfilePspFaceCamera = @"psp_face_camera";
static NSString *const kProfilePspDpadCamera = @"psp_dpad_camera";
static NSString *const kProfilePspShoulderCamera = @"psp_shoulder_camera";

@interface LibretroControllerProfile ()
- (instancetype)initWithIdentifier:(NSString *)identifier
                           nameKey:(NSString *)nameKey
                        summaryKey:(NSString *)summaryKey
                         overrides:(NSDictionary<NSString *, NSString *> *)overrides;
@end

@implementation LibretroControllerProfile

- (instancetype)initWithIdentifier:(NSString *)identifier
                           nameKey:(NSString *)nameKey
                        summaryKey:(NSString *)summaryKey
                         overrides:(NSDictionary<NSString *, NSString *> *)overrides {
  self = [super init];
  if (self != nil) {
    _identifier = [identifier copy];
    _nameKey = [nameKey copy];
    _summaryKey = [summaryKey copy];
    _overrides = [overrides copy];
  }
  return self;
}

@end

static NSString *NormalizedConsole(NSString *console) {
  if (![console isKindOfClass:[NSString class]]) return @"";
  NSString *lower = console.lowercaseString;
  if ([lower isEqualToString:@"pspminis"]) return @"psp";
  return lower;
}

static NSDictionary<NSString *, NSString *> *SanitizedOverrides(NSDictionary *source) {
  if (![source isKindOfClass:[NSDictionary class]] || source.count == 0) return @{};
  NSMutableDictionary<NSString *, NSString *> *clean = [NSMutableDictionary dictionaryWithCapacity:source.count];
  for (id key in source) {
    id value = source[key];
    if ([key isKindOfClass:[NSString class]] && [value isKindOfClass:[NSString class]]) {
      clean[(NSString *)key] = (NSString *)value;
    }
  }
  return [clean copy];
}

static NSSet<NSString *> *KnownRemappableElements(void) {
  static NSSet<NSString *> *elements;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSMutableSet<NSString *> *set = [NSMutableSet setWithArray:LibretroGamepadElements()];
    [set addObjectsFromArray:LibretroGamepadRightStickElements()];
    elements = [set copy];
  });
  return elements;
}

static NSDictionary<NSString *, NSString *> *CanonicalOverrides(NSDictionary *overrides, LibretroInputMap *map) {
  if (![overrides isKindOfClass:[NSDictionary class]] || overrides.count == 0) return @{};
  NSSet<NSString *> *allowed = KnownRemappableElements();
  NSMutableDictionary<NSString *, NSString *> *canonical = [NSMutableDictionary dictionary];
  for (id rawElement in overrides) {
    if (![rawElement isKindOfClass:[NSString class]]) continue;
    NSString *element = (NSString *)rawElement;
    if (![allowed containsObject:element]) continue;
    id choice = overrides[element];
    if (![choice isKindOfClass:[NSString class]]) continue;
    NSString *resolved = [map canonicalInput:(NSString *)choice];
    if (resolved == nil) continue;
    LibretroInputTargetKind kind = [map targetForInput:resolved].kind;
    if (kind != LibretroInputTargetButton && kind != LibretroInputTargetAnalog &&
        kind != LibretroInputTargetAction) {
      continue;
    }
    NSString *defaultInput = [map defaultInputForGamepadElement:element];
    if (defaultInput != nil && [resolved isEqualToString:defaultInput]) continue;
    canonical[element] = resolved;
  }
  return [canonical copy];
}

/// Normalizes a title or file stem into:
/// - `paddedWords`: ASCII lowercase alphanumeric tokens separated by single
///   spaces with leading and trailing spaces (`" star wars battlefront ii "`);
/// - `compact`: ASCII lowercase alphanumeric characters only (used for exact
///   9-character PSP UMD serial codes such as `ulus10053`).
static void NormalizeCandidate(NSString *raw, NSMutableString *paddedWords, NSMutableString *compact) {
  if (![raw isKindOfClass:[NSString class]] || raw.length == 0) return;
  static NSLocale *posix;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    posix = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
  });
  NSString *folded = [[raw stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch
                                               locale:posix] lowercaseStringWithLocale:posix];
  if (compact.length > 0) [compact appendString:@"|"];
  BOOL inWord = NO;
  NSUInteger length = folded.length;
  for (NSUInteger index = 0; index < length; index++) {
    unichar ch = [folded characterAtIndex:index];
    BOOL alnum = (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9');
    if (alnum) {
      if (!inWord && paddedWords.length == 0) [paddedWords appendString:@" "];
      [paddedWords appendFormat:@"%C", ch];
      [compact appendFormat:@"%C", ch];
      inWord = YES;
    } else if (inWord) {
      [paddedWords appendString:@" "];
      inWord = NO;
    }
  }
  if (inWord) [paddedWords appendString:@" "];
}

static BOOL MatchesWordPatterns(NSString *paddedWords, NSArray<NSString *> *patterns) {
  if (paddedWords.length < 3) return NO;
  for (NSString *pattern in patterns) {
    NSString *needle = [NSString stringWithFormat:@" %@ ", pattern];
    if ([paddedWords rangeOfString:needle options:NSLiteralSearch].location != NSNotFound) return YES;
  }
  return NO;
}

static BOOL MatchesSerials(NSString *compact, NSArray<NSString *> *serials) {
  if (compact.length < 9) return NO;
  for (NSString *serial in serials) {
    if ([compact rangeOfString:serial options:NSLiteralSearch].location != NSNotFound) return YES;
  }
  return NO;
}

static NSArray<LibretroControllerProfile *> *PspProfiles(void) {
  static NSArray<LibretroControllerProfile *> *profiles;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    profiles = @[
      [[LibretroControllerProfile alloc] initWithIdentifier:kProfilePspStandard
                                                    nameKey:@"pspProfileStandard"
                                                 summaryKey:@"pspProfileStandardSummary"
                                                  overrides:@{}],
      // Twin-stick shooter layout: right stick drives △○✕□ camera/aim and
      // LT/RT mirror L/R (Battlefront, Medal of Honor, SOCOM, Syphon Filter,
      // Resistance, Peace Walker).
      [[LibretroControllerProfile alloc] initWithIdentifier:kProfilePspShooter
                                                    nameKey:@"pspProfileShooter"
                                                 summaryKey:@"pspProfileShooterSummary"
                                                  overrides:@{
                                                    @"rightStickUp" : @"x",
                                                    @"rightStickDown" : @"b",
                                                    @"rightStickLeft" : @"y",
                                                    @"rightStickRight" : @"a",
                                                    @"leftTrigger" : @"l",
                                                    @"rightTrigger" : @"r",
                                                  }],
      // Right stick drives △○✕□ without touching triggers.
      [[LibretroControllerProfile alloc] initWithIdentifier:kProfilePspFaceCamera
                                                    nameKey:@"pspProfileFaceCamera"
                                                 summaryKey:@"pspProfileFaceCameraSummary"
                                                  overrides:@{
                                                    @"rightStickUp" : @"x",
                                                    @"rightStickDown" : @"b",
                                                    @"rightStickLeft" : @"y",
                                                    @"rightStickRight" : @"a",
                                                  }],
      // Right stick drives the D-pad ("the Claw": Monster Hunter, MGS Portable
      // Ops, God Eater, Final Fantasy Type-0, Dissidia, Tomb Raider).
      [[LibretroControllerProfile alloc] initWithIdentifier:kProfilePspDpadCamera
                                                    nameKey:@"pspProfileDpadCamera"
                                                 summaryKey:@"pspProfileDpadCameraSummary"
                                                  overrides:@{
                                                    @"rightStickUp" : @"up",
                                                    @"rightStickDown" : @"down",
                                                    @"rightStickLeft" : @"left",
                                                    @"rightStickRight" : @"right",
                                                  }],
      // Right stick horizontal turns L/R camera (Crisis Core, Kingdom Hearts
      // Birth by Sleep, Ratchet & Clank, Daxter, Persona 3 Portable).
      [[LibretroControllerProfile alloc] initWithIdentifier:kProfilePspShoulderCamera
                                                    nameKey:@"pspProfileShoulderCamera"
                                                 summaryKey:@"pspProfileShoulderCameraSummary"
                                                  overrides:@{
                                                    @"rightStickLeft" : @"l",
                                                    @"rightStickRight" : @"r",
                                                  }],
    ];
  });
  return profiles;
}

@implementation LibretroControllerProfiles

+ (NSArray<LibretroControllerProfile *> *)profilesForConsole:(NSString *)console {
  if ([NormalizedConsole(console) isEqualToString:@"psp"]) return PspProfiles();
  return @[];
}

+ (nullable LibretroControllerProfile *)profileWithIdentifier:(NSString *)identifier
                                                      console:(NSString *)console {
  if (![identifier isKindOfClass:[NSString class]] || identifier.length == 0) return nil;
  for (LibretroControllerProfile *profile in [self profilesForConsole:console]) {
    if ([profile.identifier isEqualToString:identifier]) return profile;
  }
  return nil;
}

+ (nullable LibretroControllerProfile *)recommendedProfileForConsole:(NSString *)console
                                                           gameTitle:(nullable NSString *)gameTitle
                                                         contentPath:(nullable NSString *)contentPath {
  if (![NormalizedConsole(console) isEqualToString:@"psp"]) return nil;

  NSMutableString *paddedWords = [NSMutableString string];
  NSMutableString *compact = [NSMutableString string];
  NormalizeCandidate(gameTitle, paddedWords, compact);
  if ([contentPath isKindOfClass:[NSString class]] && contentPath.length > 0) {
    NSString *stem = contentPath.lastPathComponent.stringByDeletingPathExtension;
    NormalizeCandidate(stem, paddedWords, compact);
  }
  if (paddedWords.length == 0 && compact.length == 0) return nil;

  // 1. Face-button camera shooters (+ LT/RT -> L/R). Checked first so MGS
  //    Peace Walker matches Shooter while MGS Portable Ops matches D-pad.
  static NSArray<NSString *> *shooterPatterns;
  static NSArray<NSString *> *battlefrontSerials;
  static NSArray<NSString *> *dpadCameraPatterns;
  static NSArray<NSString *> *shoulderCameraPatterns;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    shooterPatterns = @[
      @"star wars battlefront",
      @"battlefront ii",
      @"battlefront 2",
      @"renegade squadron",
      @"elite squadron",
      @"swbf2",
      @"swbf",
      @"medal of honor",
      @"moh heroes",
      @"fireteam bravo",
      @"syphon filter",
      @"resistance retribution",
      @"call of duty",
      @"les chemins de la victoire",
      @"brothers in arms",
      @"coded arms",
      @"splinter cell",
      @"rainbow six",
      @"ghost recon",
      @"peace walker",
      @"ghost in the shell",
      @"gun showdown",
      @"armored core 3",
      @"armored core silent line",
      @"armored core last raven",
      @"chili con carnage",
      @"miami vice",
      @"dead to rights",
      @"king kong",
    ];
    // Verified regional UMD serials for the three PSP Battlefront titles
    // (Battlefront II, Renegade Squadron, Elite Squadron).
    battlefrontSerials = @[
      @"ulus10053", @"ules00183",
      @"ulus10292", @"ules00861",
      @"ulus10390", @"ules01214",
    ];
    dpadCameraPatterns = @[
      @"monster hunter freedom",
      @"monster hunter portable",
      @"mhfu",
      @"mhp3rd",
      @"mhp3",
      @"mhp2g",
      @"portable ops",
      @"god eater",
      @"gods eater",
      @"phantasy star portable",
      @"final fantasy type 0",
      @"final fantasy reishiki",
      @"ff type 0",
      @"dissidia",
      @"toukiden",
      @"lord of arcana",
      @"lord of apocalypse",
      @"3rd birthday",
      @"tomb raider",
      @"prince of persia",
      @"valkyria chronicles",
      @"white knight chronicles",
      @"bounty hounds",
      @"sword art online",
    ];
    shoulderCameraPatterns = @[
      @"crisis core",
      @"kingdom hearts",
      @"ratchet clank",
      @"ratchet and clank",
      @"ratchet et clank",
      @"secret agent clank",
      @"daxter",
      @"persona 3",
      @"p3p",
      @"trails in the sky",
      @"sora no kiseki",
      @"medievil",
      @"ape escape on the loose",
      @"ape escape p",
      @"saru get you p",
      @"brave story",
      @"gurumin",
      @"crash of the titans",
      @"mind over mutant",
      @"generation mutant",
      @"tenchu",
      @"shinobido",
      @"way of the samurai",
      @"untold legends",
    ];
  });

  if (MatchesWordPatterns(paddedWords, shooterPatterns) || MatchesSerials(compact, battlefrontSerials)) {
    return [self profileWithIdentifier:kProfilePspShooter console:console];
  }
  if (MatchesWordPatterns(paddedWords, dpadCameraPatterns)) {
    return [self profileWithIdentifier:kProfilePspDpadCamera console:console];
  }
  if (MatchesWordPatterns(paddedWords, shoulderCameraPatterns)) {
    return [self profileWithIdentifier:kProfilePspShoulderCamera console:console];
  }
  return nil;
}

+ (NSDictionary<NSString *, NSString *> *)resolvedOverridesForGameStored:(nullable NSDictionary *)gameStored
                                                           consoleStored:(nullable NSDictionary *)consoleStored
                                                                 console:(NSString *)console
                                                               gameTitle:(nullable NSString *)gameTitle
                                                             contentPath:(nullable NSString *)contentPath
                                                        usingGameDefault:(nullable BOOL *)usingGameDefault {
  if (usingGameDefault != NULL) *usingGameDefault = NO;
  if ([gameStored isKindOfClass:[NSDictionary class]]) {
    return SanitizedOverrides(gameStored);
  }
  LibretroControllerProfile *gameDefault = [self recommendedProfileForConsole:console
                                                                    gameTitle:gameTitle
                                                                  contentPath:contentPath];
  if (gameDefault != nil) {
    if (usingGameDefault != NULL) *usingGameDefault = YES;
    return gameDefault.overrides;
  }
  if ([consoleStored isKindOfClass:[NSDictionary class]]) {
    return SanitizedOverrides(consoleStored);
  }
  return @{};
}

+ (nullable LibretroControllerProfile *)matchingProfileForOverrides:(nullable NSDictionary *)overrides
                                                            console:(NSString *)console
                                                           inputMap:(nullable LibretroInputMap *)inputMap {
  NSArray<LibretroControllerProfile *> *profiles = [self profilesForConsole:console];
  if (profiles.count == 0) return nil;
  LibretroInputMap *map = inputMap ?: [LibretroInputMap mapForConsole:NormalizedConsole(console)];
  NSDictionary<NSString *, NSString *> *target = CanonicalOverrides(overrides, map);
  for (LibretroControllerProfile *profile in profiles) {
    if ([CanonicalOverrides(profile.overrides, map) isEqualToDictionary:target]) return profile;
  }
  return nil;
}

@end
