// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <utility>
#include <vector>
#include "DolphinControllerProfiles.h"

extern "C" char* neostation_dolphin_menu_snapshot(int32_t, int32_t);
extern "C" int32_t neostation_dolphin_menu_apply(const char*);

static bool DOLControllerProfileFailed(const char* reason) {
  NSLog(@"[Dolphin Profile] Controller profile apply refused: %s", reason);
  return false;
}

static bool DOLApplyDonorRequest(NSDictionary* request) {
  NSData* data = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
  if (!data) return false;
  NSString* json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  return json && neostation_dolphin_menu_apply(json.UTF8String) != 0;
}

static NSDictionary* DOLReadControllerSnapshot(bool wii, int32_t slot) {
  char* text = neostation_dolphin_menu_snapshot(wii ? 1 : 0, slot);
  if (!text) return nil;
  NSData* data = [NSData dataWithBytes:text length:std::strlen(text)];
  std::free(text);
  id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [decoded isKindOfClass:NSDictionary.class] ? (NSDictionary*)decoded : nil;
}

static bool DOLParseControls(NSDictionary* snapshot, std::map<std::string, std::string>& out) {
  out.clear();
  id controls = snapshot[@"controls"];
  if (![controls isKindOfClass:NSArray.class]) return false;
  for (id item in (NSArray*)controls) {
    if (![item isKindOfClass:NSDictionary.class]) return false;
    id cid = ((NSDictionary*)item)[@"id"];
    id expr = ((NSDictionary*)item)[@"expression"];
    if (![cid isKindOfClass:NSString.class] || ![expr isKindOfClass:NSString.class]) continue;
    const char* cidUtf8 = [(NSString*)cid UTF8String];
    const char* exprUtf8 = [(NSString*)expr UTF8String];
    if (cidUtf8 && exprUtf8) out[cidUtf8] = exprUtf8;
  }
  return true;
}

struct DOLSingleControllerRollback {
  bool applied = false;
  bool wii = true;
  int32_t slot = 0;
  bool switchedDevice = false;
  std::string previousDevice;
  bool changedExtension = false;
  NSString* previousExtGroup = nil;
  NSNumber* previousExtIndex = nil;
  std::vector<std::pair<std::string, std::string>> appliedPrevious;
};

static void DOLRollbackSingleController(const DOLSingleControllerRollback& rb) {
  if (!rb.applied && !rb.switchedDevice && !rb.changedExtension && rb.appliedPrevious.empty())
    return;
  NSNumber* wiiNum = @(rb.wii);
  for (auto rit = rb.appliedPrevious.rbegin(); rit != rb.appliedPrevious.rend(); ++rit) {
    NSString* undoId = [NSString stringWithUTF8String:rit->first.c_str()];
    NSString* undoExpr = [NSString stringWithUTF8String:rit->second.c_str()];
    if (undoId && undoExpr) {
      DOLApplyDonorRequest(@{
        @"kind": @"binding", @"wii": wiiNum, @"slot": @(rb.slot),
        @"id": undoId, @"expression": undoExpr,
      });
    }
  }
  if (rb.wii && rb.changedExtension && rb.previousExtGroup && rb.previousExtIndex) {
    DOLApplyDonorRequest(@{
      @"kind": @"extension", @"wii": @YES, @"slot": @(rb.slot),
      @"group": rb.previousExtGroup, @"index": rb.previousExtIndex,
    });
  }
  if (rb.switchedDevice && !rb.previousDevice.empty()) {
    NSString* prev = [NSString stringWithUTF8String:rb.previousDevice.c_str()];
    if (prev) {
      DOLApplyDonorRequest(@{
        @"kind": @"device", @"wii": wiiNum, @"slot": @(rb.slot), @"device": prev,
      });
    }
  }
}

static bool DOLApplySingleControllerProfile(bool wii,
                                            int32_t slot,
                                            DolphinControllerProfiles::ProfileId profile,
                                            bool required,
                                            DOLSingleControllerRollback& rb) {
  rb = DOLSingleControllerRollback{};
  rb.wii = wii;
  rb.slot = slot;
  NSNumber* wiiNum = @(wii);

  NSDictionary* snapshot = DOLReadControllerSnapshot(wii, slot);
  if (!snapshot) {
    return required ? DOLControllerProfileFailed("snapshot") : true;
  }

  id currentDeviceObj = snapshot[@"device"];
  const std::string previousDevice =
      ([currentDeviceObj isKindOfClass:NSString.class] && [(NSString*)currentDeviceObj UTF8String])
          ? std::string([(NSString*)currentDeviceObj UTF8String])
          : std::string();
  rb.previousDevice = previousDevice;
  std::vector<std::string> deviceNames;
  id devices = snapshot[@"devices"];
  if ([devices isKindOfClass:NSArray.class]) {
    for (id item in (NSArray*)devices) {
      if (![item isKindOfClass:NSDictionary.class]) continue;
      id name = ((NSDictionary*)item)[@"name"];
      if ([name isKindOfClass:NSString.class] && [(NSString*)name UTF8String])
        deviceNames.emplace_back([(NSString*)name UTF8String]);
    }
  }

  std::vector<std::string> excludedDevices;
  id slotDevices = snapshot[@"slotDevices"];
  if ([slotDevices isKindOfClass:NSArray.class]) {
    NSArray* arr = (NSArray*)slotDevices;
    for (NSUInteger idx = 0; idx < arr.count && idx < 4; ++idx) {
      if ((int32_t)idx == slot) continue;
      id item = arr[idx];
      if ([item isKindOfClass:NSString.class] && [(NSString*)item UTF8String]) {
        std::string otherDev([(NSString*)item UTF8String]);
        if (DolphinControllerProfiles::IsPhysicalDeviceName(otherDev))
          excludedDevices.push_back(std::move(otherDev));
      }
    }
  }

  const std::string targetDevice =
      DolphinControllerProfiles::PreferredPhysicalDevice(previousDevice, deviceNames, excludedDevices);
  if (targetDevice.empty()) {
    return required ? DOLControllerProfileFailed("no physical controller") : true;
  }

  if (targetDevice != previousDevice) {
    NSString* deviceStr = [NSString stringWithUTF8String:targetDevice.c_str()];
    if (!deviceStr || !DOLApplyDonorRequest(@{
          @"kind": @"device", @"wii": wiiNum, @"slot": @(slot), @"device": deviceStr,
        })) {
      return DOLControllerProfileFailed("device");
    }
    rb.switchedDevice = true;
    snapshot = DOLReadControllerSnapshot(wii, slot);
    if (!snapshot) {
      DOLRollbackSingleController(rb);
      return DOLControllerProfileFailed("post-device snapshot");
    }
  }

  std::map<std::string, std::string> existingControls;
  const bool hasControls = DOLParseControls(snapshot, existingControls) &&
      (wii ? DolphinControllerProfiles::HasRequiredCoreControls(existingControls)
           : DolphinControllerProfiles::HasRequiredGCControls(existingControls));
  if (!hasControls) {
    DOLRollbackSingleController(rb);
    return required ? DOLControllerProfileFailed("controls") : true;
  }

  if (wii) {
    // Keep Nunchuk or Classic Controller untouched so Wii games (such as Mario Kart Wii)
    // never show a "reconnect previous controller" lock screen mid-session. Only attach
    // Nunchuk when the current extension is None (bare Wii Remote) or an instrument.
    std::string currentExtName;
    NSString* wantedExtGroup = nil;
    NSNumber* wantedExtIndex = nil;
    id extensions = snapshot[@"extensions"];
    if ([extensions isKindOfClass:NSArray.class]) {
      for (id item in (NSArray*)extensions) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary* ext = (NSDictionary*)item;
        if ([ext[@"selected"] boolValue]) {
          if ([ext[@"group"] isKindOfClass:NSString.class] && [ext[@"index"] isKindOfClass:NSNumber.class]) {
            rb.previousExtGroup = ext[@"group"];
            rb.previousExtIndex = ext[@"index"];
          }
          if ([ext[@"name"] isKindOfClass:NSString.class] && [(NSString*)ext[@"name"] UTF8String]) {
            currentExtName = [(NSString*)ext[@"name"] UTF8String];
          }
        }
      }
    }
    const char* wantedExtName =
        DolphinControllerProfiles::TargetExtensionForProfile(profile, currentExtName);
    if (wantedExtName[0] != '\0' && [extensions isKindOfClass:NSArray.class]) {
      NSString* wanted = [NSString stringWithUTF8String:wantedExtName];
      for (id item in (NSArray*)extensions) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary* ext = (NSDictionary*)item;
        if ([ext[@"name"] isEqual:wanted] && [ext[@"group"] isKindOfClass:NSString.class] &&
            [ext[@"index"] isKindOfClass:NSNumber.class]) {
          wantedExtGroup = ext[@"group"];
          wantedExtIndex = ext[@"index"];
          break;
        }
      }
    }

    if (wantedExtGroup && wantedExtIndex &&
        !(rb.previousExtGroup && [rb.previousExtGroup isEqual:wantedExtGroup] &&
          rb.previousExtIndex && [rb.previousExtIndex isEqual:wantedExtIndex])) {
      if (!DOLApplyDonorRequest(@{
            @"kind": @"extension", @"wii": @YES, @"slot": @(slot),
            @"group": wantedExtGroup, @"index": wantedExtIndex,
          })) {
        DOLRollbackSingleController(rb);
        return DOLControllerProfileFailed("extension");
      }
      rb.changedExtension = true;
    }
  }

  const auto desired = wii
      ? DolphinControllerProfiles::BindingsForProfile(profile, slot)
      : DolphinControllerProfiles::GCBindingsForProfile(profile, slot);
  rb.appliedPrevious.reserve(desired.size());

  for (const auto& [controlId, wantedExpr] : desired) {
    const auto it = existingControls.find(controlId);
    if (it == existingControls.end()) continue;
    if (it->second == wantedExpr) continue;
    NSString* cid = [NSString stringWithUTF8String:controlId.c_str()];
    NSString* expr = [NSString stringWithUTF8String:wantedExpr.c_str()];
    if (!cid || !expr || !DOLApplyDonorRequest(@{
          @"kind": @"binding", @"wii": wiiNum, @"slot": @(slot),
          @"id": cid, @"expression": expr,
        })) {
      DOLRollbackSingleController(rb);
      return DOLControllerProfileFailed("binding");
    }
    rb.appliedPrevious.emplace_back(controlId, it->second);
  }

  rb.applied = true;
  return true;
}

static bool DOLApplyControllerProfileForTargetOnRuntime(bool primaryWii,
                                                        int32_t slot,
                                                        NSString* profileKey) {
  @autoreleasepool {
    if (!DolphinShakeAssignment::ValidSlot(slot)) return DOLControllerProfileFailed("player");
    if (![profileKey isKindOfClass:NSString.class] || !profileKey.UTF8String)
      return DOLControllerProfileFailed("profile");
    const auto profile = DolphinControllerProfiles::ParseProfileKey(profileKey.UTF8String);
    if (profile == DolphinControllerProfiles::ProfileId::Custom)
      return DOLControllerProfileFailed("unknown profile");

    // Apply to BOTH the primary controller (Wii or GC) and its companion controller
    // (GC or Wii) atomically so games like Mario Kart Wii that default to GameCube
    // Port 1 when a gamepad is connected receive identical bindings in-game.
    DOLSingleControllerRollback primaryRb;
    if (!DOLApplySingleControllerProfile(primaryWii, slot, profile, /*required=*/true, primaryRb))
      return false;

    DOLSingleControllerRollback companionRb;
    if (!DOLApplySingleControllerProfile(!primaryWii, slot, profile, /*required=*/false, companionRb)) {
      DOLRollbackSingleController(primaryRb);
      return false;
    }
    return true;
  }
}

bool DOLApplyControllerProfileOnRuntime(int32_t slot, NSString* profileKey) {
  return DOLApplyControllerProfileForTargetOnRuntime(true, slot, profileKey);
}

bool DOLApplyControllerProfileRequestOnRuntime(id _Nullable request) {
  if (!DOLIsControllerProfileRequest(request)) return DOLControllerProfileFailed("kind");
  NSDictionary* values = (NSDictionary*)request;
  id wii = values[@"wii"];
  if (![wii isKindOfClass:NSNumber.class])
    return DOLControllerProfileFailed("controller type");
  id slot = values[@"slot"];
  if (![slot isKindOfClass:NSNumber.class]) return DOLControllerProfileFailed("player");
  const double number = [slot doubleValue];
  if (!std::isfinite(number) || number != std::floor(number) || number < 0 || number > 3)
    return DOLControllerProfileFailed("player");
  id profile = values[@"profile"];
  if (![profile isKindOfClass:NSString.class]) return DOLControllerProfileFailed("profile");
  return DOLApplyControllerProfileForTargetOnRuntime([wii boolValue], (int32_t)number, (NSString*)profile);
}

static NSString* const kDOLControllerProfilePerGameKey = @"NeoStation.Dolphin.ControllerProfile.PerGame";
static NSString* const kDOLControllerProfileAutoPreloadedKey = @"NeoStation.Dolphin.ControllerProfile.AutoPreloaded";
static NSString* const kDOLControllerProfileMigrationVersionKey = @"NeoStation.Dolphin.ControllerProfile.MigrationVersion";
static const NSInteger kDOLControllerProfileCurrentMigrationVersion = 3;

static NSString* DOLGameProfileStorageKey(NSString* _Nullable gameId, NSString* _Nullable gameTitle) {
  const std::string idStr =
      ([gameId isKindOfClass:NSString.class] && gameId.UTF8String) ? std::string(gameId.UTF8String) : std::string();
  const std::string titleStr =
      ([gameTitle isKindOfClass:NSString.class] && gameTitle.UTF8String) ? std::string(gameTitle.UTF8String) : std::string();
  const std::string key = DolphinControllerProfiles::NormalizedGameProfileKey(idStr, titleStr);
  return key.empty() ? nil : [NSString stringWithUTF8String:key.c_str()];
}

void DOLRecordExplicitControllerProfileChoiceForSlot(NSString* _Nullable gameId,
                                                     NSString* _Nullable gameTitle,
                                                     int32_t slot,
                                                     NSString* _Nullable choiceKey) {
  @autoreleasepool {
    if (!DolphinShakeAssignment::ValidSlot(slot)) return;
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    if (slot == 0) [defaults setBool:NO forKey:kDOLControllerProfileAutoPreloadedKey];
    NSString* baseKey = DOLGameProfileStorageKey(gameId, gameTitle);
    if (!baseKey.length) return;
    NSString* storageKey = slot == 0
        ? baseKey
        : [NSString stringWithFormat:@"%@#slot%d", baseKey, (int)slot];
    const std::string raw = ([choiceKey isKindOfClass:NSString.class] && choiceKey.UTF8String)
        ? std::string(choiceKey.UTF8String) : std::string();
    const auto parsed = DolphinControllerProfiles::ParseProfileKey(raw);
    NSString* canonical = [NSString stringWithUTF8String:DolphinControllerProfiles::ProfileKey(parsed)];
    NSDictionary* existing = [defaults dictionaryForKey:kDOLControllerProfilePerGameKey];
    NSMutableDictionary* updated = existing ? [existing mutableCopy] : [NSMutableDictionary dictionary];
    updated[storageKey] = canonical;
    [defaults setObject:updated forKey:kDOLControllerProfilePerGameKey];
  }
}

void DOLRecordExplicitControllerProfileChoice(NSString* _Nullable gameId,
                                              NSString* _Nullable gameTitle,
                                              NSString* _Nullable choiceKey) {
  DOLRecordExplicitControllerProfileChoiceForSlot(gameId, gameTitle, 0, choiceKey);
}

bool DOLApplyPreloadedControllerProfileIfNeededOnRuntime(NSString* _Nullable gameId,
                                                         NSString* _Nullable gameTitle) {
  @autoreleasepool {
    NSDictionary* wiiSnapshot = DOLReadControllerSnapshot(true, 0);
    NSDictionary* gcSnapshot = DOLReadControllerSnapshot(false, 0);
    const BOOL hasWiiPhysical = DOLHasPhysicalControllerInSnapshot(wiiSnapshot);
    const BOOL hasGcPhysical = DOLHasPhysicalControllerInSnapshot(gcSnapshot);
    if (!hasWiiPhysical && !hasGcPhysical) return false;

    const auto currentWii = hasWiiPhysical
        ? DOLDetectControllerProfileFromSnapshot(wiiSnapshot, 0)
        : DolphinControllerProfiles::ProfileId::Custom;
    const auto currentGc = hasGcPhysical
        ? DOLDetectControllerProfileFromSnapshot(gcSnapshot, 0)
        : DolphinControllerProfiles::ProfileId::Custom;
    auto allMatch = [&](DolphinControllerProfiles::ProfileId target) {
      return (!hasWiiPhysical || currentWii == target) &&
             (!hasGcPhysical || currentGc == target);
    };
    const bool primaryWii = hasWiiPhysical;

    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    NSString* gameKey = DOLGameProfileStorageKey(gameId, gameTitle);
    const std::string idStr =
        ([gameId isKindOfClass:NSString.class] && gameId.UTF8String) ? std::string(gameId.UTF8String) : std::string();
    const std::string titleStr =
        ([gameTitle isKindOfClass:NSString.class] && gameTitle.UTF8String) ? std::string(gameTitle.UTF8String) : std::string();
    const auto recommended = DolphinControllerProfiles::RecommendedProfileForGame(idStr, titleStr);

    auto slotHasActivePhysicalInArray = [](NSDictionary* snap, int32_t slot) -> BOOL {
      id arr = snap[@"slotDevices"];
      if (![arr isKindOfClass:NSArray.class] || slot < 0 || slot >= (int32_t)[(NSArray*)arr count])
        return NO;
      id dev = ((NSArray*)arr)[(NSUInteger)slot];
      return [dev isKindOfClass:NSString.class] && [(NSString*)dev hasPrefix:@"MFi/"];
    };

    auto applySecondaryActiveSlots = [&](DolphinControllerProfiles::ProfileId target,
                                         bool onlyIfCurrentlyMKWii) -> bool {
      NSDictionary* perGameMap = [defaults dictionaryForKey:kDOLControllerProfilePerGameKey];
      bool anyChanged = false;
      for (int32_t slot = 1; slot < 4; ++slot) {
        const BOOL slotHasW = slotHasActivePhysicalInArray(wiiSnapshot, slot);
        const BOOL slotHasG = slotHasActivePhysicalInArray(gcSnapshot, slot);
        if (!slotHasW && !slotHasG) continue;
        DolphinControllerProfiles::ProfileId slotTarget = target;
        if (gameKey.length) {
          NSString* slotKey = [NSString stringWithFormat:@"%@#slot%d", gameKey, (int)slot];
          id slotStored = perGameMap[slotKey];
          if ([slotStored isKindOfClass:NSString.class] && [(NSString*)slotStored UTF8String]) {
            const auto explicitChoice =
                DolphinControllerProfiles::ParseProfileKey([(NSString*)slotStored UTF8String]);
            // Preserve custom per-player remappings across hotplug and game relaunches.
            if (explicitChoice == DolphinControllerProfiles::ProfileId::Custom) continue;
            slotTarget = explicitChoice;
          }
        }
        NSString* key = [NSString stringWithUTF8String:DolphinControllerProfiles::ProfileKey(slotTarget)];
        if (!key.length) continue;
        NSDictionary* wSnap = slotHasW ? DOLReadControllerSnapshot(true, slot) : nil;
        NSDictionary* gSnap = slotHasG ? DOLReadControllerSnapshot(false, slot) : nil;
        const BOOL hasW = DOLSlotHasPhysicalControllerInSnapshot(wSnap);
        const BOOL hasG = DOLSlotHasPhysicalControllerInSnapshot(gSnap);
        if (!hasW && !hasG) continue;
        const auto curW = hasW ? DOLDetectControllerProfileFromSnapshot(wSnap, slot)
                               : DolphinControllerProfiles::ProfileId::Custom;
        const auto curG = hasG ? DOLDetectControllerProfileFromSnapshot(gSnap, slot)
                               : DolphinControllerProfiles::ProfileId::Custom;
        if (onlyIfCurrentlyMKWii &&
            curW != DolphinControllerProfiles::ProfileId::MarioKartWii &&
            curG != DolphinControllerProfiles::ProfileId::MarioKartWii) {
          continue;
        }
        if ((!hasW || curW == slotTarget) && (!hasG || curG == slotTarget)) continue;
        if (DOLApplyControllerProfileForTargetOnRuntime(hasW, slot, key))
          anyChanged = true;
      }
      return anyChanged;
    };

    // One-time migration v1 -> v2 for Mario Kart Wii: older builds omitted LT from drift and
    // recorded "custom" when players opened/retried bindings trying to make LT/RT work.
    // Upgrade once if Mario Kart Wii still lacks L Trigger on drift, preserving any explicit
    // Standard choice and any future user customizations made on v2+.
    const NSInteger migrationVersion = [defaults integerForKey:kDOLControllerProfileMigrationVersionKey];
    if (recommended == DolphinControllerProfiles::ProfileId::MarioKartWii &&
        migrationVersion < kDOLControllerProfileCurrentMigrationVersion) {
      NSDictionary* existingPerGame = [defaults dictionaryForKey:kDOLControllerProfilePerGameKey];
      id existingStored = gameKey.length ? existingPerGame[gameKey] : nil;
      const auto existingChoice = ([existingStored isKindOfClass:NSString.class] && [(NSString*)existingStored UTF8String])
          ? DolphinControllerProfiles::ParseProfileKey([(NSString*)existingStored UTF8String])
          : DolphinControllerProfiles::ProfileId::MarioKartWii;
      if (existingChoice != DolphinControllerProfiles::ProfileId::StandardPhysical && !allMatch(recommended)) {
        NSString* key = [NSString stringWithUTF8String:DolphinControllerProfiles::ProfileKey(recommended)];
        const bool upgraded = key && DOLApplyControllerProfileForTargetOnRuntime(primaryWii, 0, key);
        if (upgraded) {
          applySecondaryActiveSlots(recommended, /*onlyIfCurrentlyMKWii=*/false);
          [defaults setInteger:kDOLControllerProfileCurrentMigrationVersion forKey:kDOLControllerProfileMigrationVersionKey];
          if (gameKey.length && existingStored != nil &&
              existingChoice == DolphinControllerProfiles::ProfileId::Custom) {
            NSMutableDictionary* updated = existingPerGame ? [existingPerGame mutableCopy] : [NSMutableDictionary dictionary];
            [updated removeObjectForKey:gameKey];
            [defaults setObject:updated forKey:kDOLControllerProfilePerGameKey];
          }
          [defaults setBool:YES forKey:kDOLControllerProfileAutoPreloadedKey];
        }
        return upgraded;
      }
      [defaults setInteger:kDOLControllerProfileCurrentMigrationVersion forKey:kDOLControllerProfileMigrationVersionKey];
    }

    NSDictionary* perGame = [defaults dictionaryForKey:kDOLControllerProfilePerGameKey];
    id stored = gameKey.length ? perGame[gameKey] : nil;

    if ([stored isKindOfClass:NSString.class] && [(NSString*)stored UTF8String]) {
      const auto wanted = DolphinControllerProfiles::ParseProfileKey([(NSString*)stored UTF8String]);
      [defaults setBool:NO forKey:kDOLControllerProfileAutoPreloadedKey];
      if (wanted == DolphinControllerProfiles::ProfileId::Custom) return false;
      bool changed = false;
      if (!allMatch(wanted)) {
        NSString* key = [NSString stringWithUTF8String:DolphinControllerProfiles::ProfileKey(wanted)];
        changed = key && DOLApplyControllerProfileForTargetOnRuntime(primaryWii, 0, key);
      }
      changed |= applySecondaryActiveSlots(wanted, /*onlyIfCurrentlyMKWii=*/false);
      return changed;
    }

    if (recommended != DolphinControllerProfiles::ProfileId::Custom) {
      bool changed = false;
      if (!allMatch(recommended)) {
        NSString* key = [NSString stringWithUTF8String:DolphinControllerProfiles::ProfileKey(recommended)];
        changed = key && DOLApplyControllerProfileForTargetOnRuntime(primaryWii, 0, key);
      }
      changed |= applySecondaryActiveSlots(recommended, /*onlyIfCurrentlyMKWii=*/false);
      if (changed || allMatch(recommended))
        [defaults setBool:YES forKey:kDOLControllerProfileAutoPreloadedKey];
      return changed;
    }

    if ([defaults boolForKey:kDOLControllerProfileAutoPreloadedKey]) {
      bool restored = false;
      if (currentWii == DolphinControllerProfiles::ProfileId::MarioKartWii ||
          currentGc == DolphinControllerProfiles::ProfileId::MarioKartWii) {
        restored = DOLApplyControllerProfileForTargetOnRuntime(primaryWii, 0, @"standard_physical");
      }
      restored |= applySecondaryActiveSlots(DolphinControllerProfiles::ProfileId::StandardPhysical,
                                            /*onlyIfCurrentlyMKWii=*/true);
      if (restored) [defaults setBool:NO forKey:kDOLControllerProfileAutoPreloadedKey];
      return restored;
    }
    return false;
  }
}

NSDictionary* _Nullable DOLReadControllerBindingsDiagnosticsOnRuntime(int32_t slot) {
  @autoreleasepool {
    if (!DolphinShakeAssignment::ValidSlot(slot)) return nil;
    NSDictionary* wiiSnap = DOLReadControllerSnapshot(true, slot);
    NSDictionary* gcSnap = DOLReadControllerSnapshot(false, slot);
    auto extractExpr = ^NSString*(NSDictionary* snap, NSString* cid) {
      id controls = snap[@"controls"];
      if (![controls isKindOfClass:NSArray.class]) return @"";
      for (id item in (NSArray*)controls) {
        if ([item isKindOfClass:NSDictionary.class] && [((NSDictionary*)item)[@"id"] isEqual:cid]) {
          id expr = ((NSDictionary*)item)[@"expression"];
          return [expr isKindOfClass:NSString.class] ? (NSString*)expr : @"";
        }
      }
      return @"";
    };
    NSString* extName = @"";
    id extensions = wiiSnap[@"extensions"];
    if ([extensions isKindOfClass:NSArray.class]) {
      for (id item in (NSArray*)extensions) {
        if ([item isKindOfClass:NSDictionary.class] && [((NSDictionary*)item)[@"selected"] boolValue]) {
          id n = ((NSDictionary*)item)[@"name"];
          if ([n isKindOfClass:NSString.class]) extName = (NSString*)n;
          break;
        }
      }
    }
    const auto wiiProf = DOLDetectControllerProfileFromSnapshot(wiiSnap, slot);
    const auto gcProf = DOLDetectControllerProfileFromSnapshot(gcSnap, slot);
    return @{
      @"slot": @(slot),
      @"wiiDevice": [wiiSnap[@"device"] isKindOfClass:NSString.class] ? wiiSnap[@"device"] : @"",
      @"wiiExtension": extName,
      @"wiiProfile": [NSString stringWithUTF8String:DolphinControllerProfiles::ProfileKey(wiiProf)],
      @"wiiDriftB": extractExpr(wiiSnap, @"Buttons/B"),
      @"wiiNunchukZ": extractExpr(wiiSnap, @"Extension/Nunchuk/Buttons/Z"),
      @"wiiClassicR": extractExpr(wiiSnap, @"Extension/Classic/Triggers/R"),
      @"gcDevice": [gcSnap[@"device"] isKindOfClass:NSString.class] ? gcSnap[@"device"] : @"",
      @"gcProfile": [NSString stringWithUTF8String:DolphinControllerProfiles::ProfileKey(gcProf)],
      @"gcTriggerR": extractExpr(gcSnap, @"Triggers/R"),
      @"gcTriggerL": extractExpr(gcSnap, @"Triggers/L"),
    };
  }
}

NSDictionary* _Nullable DOLReadMultiSlotControllerDiagnosticsOnRuntime(void) {
  @autoreleasepool {
    NSDictionary* gcSnap = DOLReadControllerSnapshot(false, 0);
    NSDictionary* wiiSnap = DOLReadControllerSnapshot(true, 0);
    if (!gcSnap && !wiiSnap) return nil;
    NSArray* gcDevices = [gcSnap[@"slotDevices"] isKindOfClass:NSArray.class] ? gcSnap[@"slotDevices"] : @[];
    NSArray* gcPorts = [gcSnap[@"slotPortsActive"] isKindOfClass:NSArray.class] ? gcSnap[@"slotPortsActive"] : @[];
    NSArray* wiiDevices = [wiiSnap[@"slotDevices"] isKindOfClass:NSArray.class] ? wiiSnap[@"slotDevices"] : @[];
    NSArray* wiiPorts = [wiiSnap[@"slotPortsActive"] isKindOfClass:NSArray.class] ? wiiSnap[@"slotPortsActive"] : @[];
    NSNumber* physicalCount = [gcSnap[@"physicalCount"] isKindOfClass:NSNumber.class]
        ? gcSnap[@"physicalCount"]
        : ([wiiSnap[@"physicalCount"] isKindOfClass:NSNumber.class] ? wiiSnap[@"physicalCount"] : @0);
    return @{
      @"physicalCount": physicalCount,
      @"gcSlotDevices": gcDevices,
      @"gcSlotPortsActive": gcPorts,
      @"wiiSlotDevices": wiiDevices,
      @"wiiSlotPortsActive": wiiPorts,
    };
  }
}
