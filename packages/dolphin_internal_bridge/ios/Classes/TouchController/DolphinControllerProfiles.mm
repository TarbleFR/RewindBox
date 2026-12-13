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

static NSDictionary* DOLReadWiiSnapshot(int32_t slot) {
  char* text = neostation_dolphin_menu_snapshot(1, slot);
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

bool DOLApplyControllerProfileOnRuntime(int32_t slot, NSString* profileKey) {
  @autoreleasepool {
    if (!DolphinShakeAssignment::ValidSlot(slot)) return DOLControllerProfileFailed("player");
    if (![profileKey isKindOfClass:NSString.class] || !profileKey.UTF8String)
      return DOLControllerProfileFailed("profile");
    const auto profile = DolphinControllerProfiles::ParseProfileKey(profileKey.UTF8String);
    if (profile == DolphinControllerProfiles::ProfileId::Custom)
      return DOLControllerProfileFailed("unknown profile");

    NSDictionary* snapshot = DOLReadWiiSnapshot(slot);
    if (!snapshot) return DOLControllerProfileFailed("snapshot");

    id currentDeviceObj = snapshot[@"device"];
    const std::string previousDevice =
        ([currentDeviceObj isKindOfClass:NSString.class] && [(NSString*)currentDeviceObj UTF8String])
            ? std::string([(NSString*)currentDeviceObj UTF8String])
            : std::string();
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

    const std::string targetDevice =
        DolphinControllerProfiles::PreferredPhysicalDevice(previousDevice, deviceNames);
    if (targetDevice.empty()) return DOLControllerProfileFailed("no physical controller");

    bool switchedDevice = false;
    if (targetDevice != previousDevice) {
      NSString* deviceStr = [NSString stringWithUTF8String:targetDevice.c_str()];
      if (!deviceStr || !DOLApplyDonorRequest(@{
            @"kind": @"device", @"wii": @YES, @"slot": @(slot), @"device": deviceStr,
          })) {
        return DOLControllerProfileFailed("device");
      }
      switchedDevice = true;
      snapshot = DOLReadWiiSnapshot(slot);
      if (!snapshot) {
        if (!previousDevice.empty()) {
          NSString* prev = [NSString stringWithUTF8String:previousDevice.c_str()];
          if (prev) DOLApplyDonorRequest(@{@"kind": @"device", @"wii": @YES, @"slot": @(slot), @"device": prev});
        }
        return DOLControllerProfileFailed("post-device snapshot");
      }
    }

    std::map<std::string, std::string> existingControls;
    if (!DOLParseControls(snapshot, existingControls) ||
        !DolphinControllerProfiles::HasRequiredCoreControls(existingControls)) {
      if (switchedDevice && !previousDevice.empty()) {
        NSString* prev = [NSString stringWithUTF8String:previousDevice.c_str()];
        if (prev) DOLApplyDonorRequest(@{@"kind": @"device", @"wii": @YES, @"slot": @(slot), @"device": prev});
      }
      return DOLControllerProfileFailed("controls");
    }

    // Keep Nunchuk or Classic Controller untouched so Wii games (such as Mario Kart Wii)
    // never show a "reconnect previous controller" lock screen mid-session. Only attach
    // Nunchuk when the current extension is None (bare Wii Remote) or an instrument.
    NSString* previousExtGroup = nil;
    NSNumber* previousExtIndex = nil;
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
            previousExtGroup = ext[@"group"];
            previousExtIndex = ext[@"index"];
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

    bool changedExtension = false;
    if (wantedExtGroup && wantedExtIndex &&
        !(previousExtGroup && [previousExtGroup isEqual:wantedExtGroup] &&
          previousExtIndex && [previousExtIndex isEqual:wantedExtIndex])) {
      if (!DOLApplyDonorRequest(@{
            @"kind": @"extension", @"wii": @YES, @"slot": @(slot),
            @"group": wantedExtGroup, @"index": wantedExtIndex,
          })) {
        if (switchedDevice && !previousDevice.empty()) {
          NSString* prev = [NSString stringWithUTF8String:previousDevice.c_str()];
          if (prev) DOLApplyDonorRequest(@{@"kind": @"device", @"wii": @YES, @"slot": @(slot), @"device": prev});
        }
        return DOLControllerProfileFailed("extension");
      }
      changedExtension = true;
    }

    const auto desired = DolphinControllerProfiles::BindingsForProfile(profile, slot);
    std::vector<std::pair<std::string, std::string>> appliedPrevious;
    appliedPrevious.reserve(desired.size());

    for (const auto& [controlId, wantedExpr] : desired) {
      const auto it = existingControls.find(controlId);
      if (it == existingControls.end()) continue;
      if (it->second == wantedExpr) continue;
      NSString* cid = [NSString stringWithUTF8String:controlId.c_str()];
      NSString* expr = [NSString stringWithUTF8String:wantedExpr.c_str()];
      if (!cid || !expr || !DOLApplyDonorRequest(@{
            @"kind": @"binding", @"wii": @YES, @"slot": @(slot),
            @"id": cid, @"expression": expr,
          })) {
        for (auto rit = appliedPrevious.rbegin(); rit != appliedPrevious.rend(); ++rit) {
          NSString* undoId = [NSString stringWithUTF8String:rit->first.c_str()];
          NSString* undoExpr = [NSString stringWithUTF8String:rit->second.c_str()];
          if (undoId && undoExpr) {
            DOLApplyDonorRequest(@{
              @"kind": @"binding", @"wii": @YES, @"slot": @(slot),
              @"id": undoId, @"expression": undoExpr,
            });
          }
        }
        if (changedExtension && previousExtGroup && previousExtIndex) {
          DOLApplyDonorRequest(@{
            @"kind": @"extension", @"wii": @YES, @"slot": @(slot),
            @"group": previousExtGroup, @"index": previousExtIndex,
          });
        }
        if (switchedDevice && !previousDevice.empty()) {
          NSString* prev = [NSString stringWithUTF8String:previousDevice.c_str()];
          if (prev) DOLApplyDonorRequest(@{@"kind": @"device", @"wii": @YES, @"slot": @(slot), @"device": prev});
        }
        return DOLControllerProfileFailed("binding");
      }
      appliedPrevious.emplace_back(controlId, it->second);
    }

    return true;
  }
}

bool DOLApplyControllerProfileRequestOnRuntime(id _Nullable request) {
  if (!DOLIsControllerProfileRequest(request)) return DOLControllerProfileFailed("kind");
  NSDictionary* values = (NSDictionary*)request;
  id wii = values[@"wii"];
  if (![wii isKindOfClass:NSNumber.class] || ![wii boolValue])
    return DOLControllerProfileFailed("not a Wii Remote");
  id slot = values[@"slot"];
  if (![slot isKindOfClass:NSNumber.class]) return DOLControllerProfileFailed("player");
  const double number = [slot doubleValue];
  if (!std::isfinite(number) || number != std::floor(number) || number < 0 || number > 3)
    return DOLControllerProfileFailed("player");
  id profile = values[@"profile"];
  if (![profile isKindOfClass:NSString.class]) return DOLControllerProfileFailed("profile");
  return DOLApplyControllerProfileOnRuntime((int32_t)number, (NSString*)profile);
}

static NSString* const kDOLControllerProfilePerGameKey = @"NeoStation.Dolphin.ControllerProfile.PerGame";
static NSString* const kDOLControllerProfileAutoPreloadedKey = @"NeoStation.Dolphin.ControllerProfile.AutoPreloaded";

static NSString* DOLGameProfileStorageKey(NSString* _Nullable gameId, NSString* _Nullable gameTitle) {
  const std::string idStr =
      ([gameId isKindOfClass:NSString.class] && gameId.UTF8String) ? std::string(gameId.UTF8String) : std::string();
  const std::string titleStr =
      ([gameTitle isKindOfClass:NSString.class] && gameTitle.UTF8String) ? std::string(gameTitle.UTF8String) : std::string();
  const std::string key = DolphinControllerProfiles::NormalizedGameProfileKey(idStr, titleStr);
  return key.empty() ? nil : [NSString stringWithUTF8String:key.c_str()];
}

void DOLRecordExplicitControllerProfileChoice(NSString* _Nullable gameId,
                                              NSString* _Nullable gameTitle,
                                              NSString* _Nullable choiceKey) {
  @autoreleasepool {
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:NO forKey:kDOLControllerProfileAutoPreloadedKey];
    NSString* gameKey = DOLGameProfileStorageKey(gameId, gameTitle);
    if (!gameKey.length) return;
    const std::string raw = ([choiceKey isKindOfClass:NSString.class] && choiceKey.UTF8String)
        ? std::string(choiceKey.UTF8String) : std::string();
    const auto parsed = DolphinControllerProfiles::ParseProfileKey(raw);
    NSString* canonical = [NSString stringWithUTF8String:DolphinControllerProfiles::ProfileKey(parsed)];
    NSDictionary* existing = [defaults dictionaryForKey:kDOLControllerProfilePerGameKey];
    NSMutableDictionary* updated = existing ? [existing mutableCopy] : [NSMutableDictionary dictionary];
    updated[gameKey] = canonical;
    [defaults setObject:updated forKey:kDOLControllerProfilePerGameKey];
  }
}

bool DOLApplyPreloadedControllerProfileIfNeededOnRuntime(NSString* _Nullable gameId,
                                                         NSString* _Nullable gameTitle) {
  @autoreleasepool {
    NSDictionary* snapshot = DOLReadWiiSnapshot(0);
    if (!DOLHasPhysicalControllerInSnapshot(snapshot)) return false;

    const auto current = DOLDetectControllerProfileFromSnapshot(snapshot, 0);
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    NSString* gameKey = DOLGameProfileStorageKey(gameId, gameTitle);
    NSDictionary* perGame = [defaults dictionaryForKey:kDOLControllerProfilePerGameKey];
    id stored = gameKey.length ? perGame[gameKey] : nil;

    if ([stored isKindOfClass:NSString.class] && [(NSString*)stored UTF8String]) {
      const auto wanted = DolphinControllerProfiles::ParseProfileKey([(NSString*)stored UTF8String]);
      [defaults setBool:NO forKey:kDOLControllerProfileAutoPreloadedKey];
      if (wanted == DolphinControllerProfiles::ProfileId::Custom || current == wanted) return false;
      NSString* key = [NSString stringWithUTF8String:DolphinControllerProfiles::ProfileKey(wanted)];
      return key && DOLApplyControllerProfileOnRuntime(0, key);
    }

    const std::string idStr =
        ([gameId isKindOfClass:NSString.class] && gameId.UTF8String) ? std::string(gameId.UTF8String) : std::string();
    const std::string titleStr =
        ([gameTitle isKindOfClass:NSString.class] && gameTitle.UTF8String) ? std::string(gameTitle.UTF8String) : std::string();
    const auto recommended = DolphinControllerProfiles::RecommendedProfileForGame(idStr, titleStr);

    if (recommended != DolphinControllerProfiles::ProfileId::Custom) {
      if (current == recommended) {
        [defaults setBool:YES forKey:kDOLControllerProfileAutoPreloadedKey];
        return false;
      }
      NSString* key = [NSString stringWithUTF8String:DolphinControllerProfiles::ProfileKey(recommended)];
      const bool applied = key && DOLApplyControllerProfileOnRuntime(0, key);
      if (applied) [defaults setBool:YES forKey:kDOLControllerProfileAutoPreloadedKey];
      return applied;
    }

    if ([defaults boolForKey:kDOLControllerProfileAutoPreloadedKey] &&
        current == DolphinControllerProfiles::ProfileId::MarioKartWii) {
      const bool restored = DOLApplyControllerProfileOnRuntime(0, @"standard_physical");
      if (restored) [defaults setBool:NO forKey:kDOLControllerProfileAutoPreloadedKey];
      return restored;
    }
    return false;
  }
}
