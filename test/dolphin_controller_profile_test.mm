// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <cassert>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include "../packages/dolphin_internal_bridge/ios/Classes/TouchController/DolphinControllerProfiles.h"

static NSMutableDictionary* s_wiiSnapshot;
static NSMutableDictionary* s_gcSnapshot;
static NSMutableArray<NSDictionary*>* s_requests;
static int s_failApply;
static int s_runtimeMarker;

static NSMutableDictionary* ActiveSnapshot(bool wii) {
  return wii ? s_wiiSnapshot : s_gcSnapshot;
}

extern "C" char* neostation_dolphin_menu_snapshot(int32_t wii, int32_t slot) {
  assert(dispatch_get_specific(&s_runtimeMarker) == &s_runtimeMarker);
  assert((wii == 0 || wii == 1) && slot >= 0 && slot <= 3);
  NSMutableDictionary* snap = ActiveSnapshot(wii != 0);
  if (!snap) return nullptr;
  NSData* data = [NSJSONSerialization dataWithJSONObject:snap options:0 error:nil];
  return strdup([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding].UTF8String);
}

extern "C" int32_t neostation_dolphin_menu_apply(const char* text) {
  assert(dispatch_get_specific(&s_runtimeMarker) == &s_runtimeMarker);
  NSDictionary* request = [NSJSONSerialization JSONObjectWithData:
      [[NSString stringWithUTF8String:text] dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
  [s_requests addObject:request];
  if (s_failApply > 0 && --s_failApply == 0) return 0;
  NSMutableDictionary* snap = ActiveSnapshot([request[@"wii"] boolValue]);
  if (!snap) return 0;
  NSString* kind = request[@"kind"];
  if ([kind isEqual:@"device"]) {
    snap[@"device"] = request[@"device"];
    return 1;
  }
  if ([kind isEqual:@"extension"]) {
    NSInteger target = [request[@"index"] integerValue];
    for (NSMutableDictionary* ext in snap[@"extensions"])
      ext[@"selected"] = @([ext[@"index"] integerValue] == target);
    return 1;
  }
  if ([kind isEqual:@"binding"]) {
    for (NSMutableDictionary* c in snap[@"controls"])
      if ([c[@"id"] isEqual:request[@"id"]]) c[@"expression"] = request[@"expression"];
    return 1;
  }
  return 0;
}

static NSMutableDictionary* MakeGCSnapshot(NSString* device, BOOL hasGamepad) {
  NSMutableArray* controls = [NSMutableArray array];
  NSArray* pairs = @[
    @[@"Buttons/A", @"`Button A`"], @[@"Buttons/B", @"`Button B`"],
    @[@"Buttons/X", @"`Button X`"], @[@"Buttons/Y", @"`Button Y`"],
    @[@"Buttons/Z", @"`R Shoulder`"], @[@"Buttons/Start", @"`Menu`"],
    @[@"Triggers/L", @""], @[@"Triggers/L-Analog", @"`L Trigger`"],
    @[@"Triggers/R", @""], @[@"Triggers/R-Analog", @"`R Trigger`"],
    @[@"D-Pad/Up", @"`D-Pad Up`"], @[@"D-Pad/Down", @"`D-Pad Down`"],
    @[@"D-Pad/Left", @"`D-Pad Left`"], @[@"D-Pad/Right", @"`D-Pad Right`"],
  ];
  for (NSArray* p in pairs) [controls addObject:[@{@"id": p[0], @"expression": p[1]} mutableCopy]];
  NSMutableArray* devices = [NSMutableArray arrayWithObject:@{@"name": @"iOS/0/Touchscreen", @"inputs": @[]}];
  if (hasGamepad) [devices addObject:@{@"name": @"MFi/0/Xbox Wireless Controller", @"inputs": @[]}];
  return [@{@"device": device, @"controls": controls, @"devices": devices, @"extensions": @[]} mutableCopy];
}

static NSMutableDictionary* MakeWiiSnapshot(NSString* device, BOOL hasXbox, NSInteger extIndex) {
  NSMutableArray* controls = [NSMutableArray array];
  NSArray* pairs = @[
    @[@"Buttons/A", @"`Button A`"], @[@"Buttons/B", @"`Button B`"],
    @[@"Buttons/-", @"`Options`"], @[@"Buttons/+", @"`Menu`"],
    @[@"Shake/X", @"(`R Shoulder`) | `iOS/4/Touchscreen:Button 132`"],
    @[@"Shake/Y", @"(`R Shoulder`) | `iOS/4/Touchscreen:Button 133`"],
    @[@"Shake/Z", @"(`R Shoulder`) | `iOS/4/Touchscreen:Button 134`"],
    @[@"IR/Up", @"(`R Stick Y+`) | `iOS/4/Touchscreen:Axis 112`"],
    @[@"Extension/Nunchuk/Buttons/C", @"`L Shoulder`"],
    @[@"Extension/Nunchuk/Buttons/Z", @"`L Trigger`"],
    @[@"Extension/Classic/Triggers/L", @"`L Trigger`"],
    @[@"Extension/Classic/Triggers/R", @"`R Trigger`"],
    @[@"Extension/Classic/D-Pad/Up", @"`D-Pad Up`"],
  ];
  for (NSArray* p in pairs) [controls addObject:[@{@"id": p[0], @"expression": p[1]} mutableCopy]];
  NSMutableArray* devices = [NSMutableArray arrayWithObject:@{@"name": @"iOS/4/Touchscreen", @"inputs": @[]}];
  if (hasXbox) [devices addObject:@{@"name": @"MFi/0/Xbox Wireless Controller", @"inputs": @[]}];
  NSMutableArray* exts = [NSMutableArray arrayWithObjects:
      [@{@"group": @"Extension", @"index": @0, @"name": @"None", @"selected": @(extIndex == 0)} mutableCopy],
      [@{@"group": @"Extension", @"index": @1, @"name": @"Nunchuk", @"selected": @(extIndex == 1)} mutableCopy],
      [@{@"group": @"Extension", @"index": @2, @"name": @"Classic Controller", @"selected": @(extIndex == 2)} mutableCopy],
      nil];
  return [@{@"device": device, @"controls": controls, @"devices": devices, @"extensions": exts} mutableCopy];
}

static NSString* Expr(NSDictionary* snap, NSString* cid) {
  for (NSDictionary* c in snap[@"controls"])
    if ([c[@"id"] isEqual:cid]) return c[@"expression"];
  return nil;
}

static dispatch_queue_t s_runtime;

static bool Apply(id request) {
  __block bool ok = false;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  dispatch_async(s_runtime, ^{
    ok = DOLApplyControllerProfileRequestOnRuntime(request);
    dispatch_semaphore_signal(done);
  });
  assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
  return ok;
}

static bool ApplyPreload(NSString* gameId, NSString* gameTitle) {
  __block bool ok = false;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  dispatch_async(s_runtime, ^{
    ok = DOLApplyPreloadedControllerProfileIfNeededOnRuntime(gameId, gameTitle);
    dispatch_semaphore_signal(done);
  });
  assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
  return ok;
}

int main() { @autoreleasepool {
  s_runtime = dispatch_queue_create("test.dolphin.profile.runtime", DISPATCH_QUEUE_SERIAL);
  dispatch_queue_set_specific(s_runtime, &s_runtimeMarker, &s_runtimeMarker, nullptr);
  [NSUserDefaults.standardUserDefaults removeObjectForKey:@"NeoStation.Dolphin.ControllerProfile.PerGame"];
  [NSUserDefaults.standardUserDefaults removeObjectForKey:@"NeoStation.Dolphin.ControllerProfile.AutoPreloaded"];
  [NSUserDefaults.standardUserDefaults removeObjectForKey:@"NeoStation.Dolphin.ControllerProfile.MigrationVersion"];

  // 1. Auto-switches BOTH Wii and GameCube from Touch to MFi, attaches Nunchuk when extension was None,
  //    applies generic Mario Kart Wii bindings with RB + RT + LT (>0.25) drift and LB/X item, preserves IR & touch shake.
  s_requests = [NSMutableArray new]; s_failApply = 0;
  s_wiiSnapshot = MakeWiiSnapshot(@"iOS/4/Touchscreen", YES, 0);
  s_gcSnapshot = MakeGCSnapshot(@"iOS/0/Touchscreen", YES);
  assert(Apply(@{@"kind": @"controllerProfile", @"profile": @"mkwii", @"wii": @YES, @"slot": @0}));
  assert([s_wiiSnapshot[@"device"] isEqual:@"MFi/0/Xbox Wireless Controller"]);
  assert([s_gcSnapshot[@"device"] isEqual:@"MFi/0/Xbox Wireless Controller"]);
  assert([s_wiiSnapshot[@"extensions"][1][@"selected"] boolValue]);
  assert([Expr(s_wiiSnapshot, @"Buttons/B") isEqual:@"`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25) | `Button B`"]);
  assert([Expr(s_wiiSnapshot, @"Buttons/-") isEqual:@"`L Stick`"]);
  assert([Expr(s_wiiSnapshot, @"Shake/X") isEqual:@"(`Options`) | `iOS/4/Touchscreen:Button 132`"]);
  assert([Expr(s_wiiSnapshot, @"Extension/Nunchuk/Buttons/Z") isEqual:@"`L Shoulder` | `Button X`"]);
  assert([Expr(s_wiiSnapshot, @"Extension/Classic/Triggers/R") isEqual:@"`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25)"]);
  assert([Expr(s_wiiSnapshot, @"Extension/Classic/D-Pad/Up") isEqual:@"`D-Pad Up` | `Options`"]);
  assert([Expr(s_wiiSnapshot, @"IR/Up") isEqual:@"(`R Stick Y+`) | `iOS/4/Touchscreen:Axis 112`"]);
  assert([Expr(s_gcSnapshot, @"Triggers/R") isEqual:@"`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25)"]);
  assert([Expr(s_gcSnapshot, @"Triggers/L") isEqual:@"`L Shoulder` | `Button X`"]);
  assert([Expr(s_gcSnapshot, @"D-Pad/Up") isEqual:@"`D-Pad Up` | `Options`"]);
  assert([Expr(s_gcSnapshot, @"Buttons/Z") isEqual:@"`Button Y` | `R Stick`"]);
  assert(DOLDetectControllerProfileFromSnapshot(s_wiiSnapshot, 0) == DolphinControllerProfiles::ProfileId::MarioKartWii);
  assert(DOLDetectControllerProfileFromSnapshot(s_gcSnapshot, 0) == DolphinControllerProfiles::ProfileId::MarioKartWii);

  // 2. Preserves Classic Controller mid-game AND accepts wii: @NO requests (updating both GC & Wii).
  s_requests = [NSMutableArray new]; s_failApply = 0;
  s_wiiSnapshot = MakeWiiSnapshot(@"MFi/0/Xbox Wireless Controller", YES, 2);
  s_gcSnapshot = MakeGCSnapshot(@"MFi/0/Xbox Wireless Controller", YES);
  assert(Apply(@{@"kind": @"controllerProfile", @"profile": @"mkwii", @"wii": @NO, @"slot": @0}));
  assert([s_wiiSnapshot[@"extensions"][2][@"selected"] boolValue]);
  for (NSDictionary* req in s_requests) assert(![req[@"kind"] isEqual:@"extension"]);
  assert(DOLDetectControllerProfileFromSnapshot(s_gcSnapshot, 0) == DolphinControllerProfiles::ProfileId::MarioKartWii);
  assert(DOLDetectControllerProfileFromSnapshot(s_wiiSnapshot, 0) == DolphinControllerProfiles::ProfileId::MarioKartWii);

  // 3. Refuses cleanly when no MFi controller is connected (never touches Touch profile).
  s_requests = [NSMutableArray new]; s_failApply = 0;
  s_wiiSnapshot = MakeWiiSnapshot(@"iOS/4/Touchscreen", NO, 1);
  s_gcSnapshot = MakeGCSnapshot(@"iOS/0/Touchscreen", NO);
  assert(!Apply(@{@"kind": @"controllerProfile", @"profile": @"mkwii", @"wii": @YES, @"slot": @0}));
  assert(s_requests.count == 0);

  // 4. Full rollback across BOTH Wii and GameCube when a binding write fails partway through companion GC apply.
  s_requests = [NSMutableArray new]; s_failApply = 12;
  s_wiiSnapshot = MakeWiiSnapshot(@"MFi/0/Xbox Wireless Controller", YES, 0);
  s_gcSnapshot = MakeGCSnapshot(@"MFi/0/Xbox Wireless Controller", YES);
  assert(!Apply(@{@"kind": @"controllerProfile", @"profile": @"mkwii", @"wii": @YES, @"slot": @0}));
  assert([s_wiiSnapshot[@"extensions"][0][@"selected"] boolValue]);
  assert([Expr(s_wiiSnapshot, @"Buttons/B") isEqual:@"`Button B`"]);
  assert([Expr(s_wiiSnapshot, @"Shake/X") isEqual:@"(`R Shoulder`) | `iOS/4/Touchscreen:Button 132`"]);
  assert([Expr(s_gcSnapshot, @"Triggers/R") isEqual:@""]);
  assert([Expr(s_gcSnapshot, @"Buttons/Z") isEqual:@"`R Shoulder`"]);

  // 5. Auto-preload on Mario Kart Wii upgrades GameCube even if Wii was already mkwii, restores Standard on another Wii game, and respects explicit override.
  s_requests = [NSMutableArray new]; s_failApply = 0;
  s_wiiSnapshot = MakeWiiSnapshot(@"MFi/0/Xbox Wireless Controller", YES, 2);
  s_gcSnapshot = MakeGCSnapshot(@"MFi/0/Xbox Wireless Controller", YES);
  assert(ApplyPreload(@"RMCP01", @"Mario Kart Wii"));
  assert(DOLDetectControllerProfileFromSnapshot(s_wiiSnapshot, 0) == DolphinControllerProfiles::ProfileId::MarioKartWii);
  assert(DOLDetectControllerProfileFromSnapshot(s_gcSnapshot, 0) == DolphinControllerProfiles::ProfileId::MarioKartWii);
  assert([s_wiiSnapshot[@"extensions"][2][@"selected"] boolValue]);
  // Simulate an older install where Wii had mkwii but GameCube triggers were still blank -> auto-preload upgrades GC.
  s_gcSnapshot = MakeGCSnapshot(@"MFi/0/Xbox Wireless Controller", YES);
  assert(ApplyPreload(@"RMCP01", @"Mario Kart Wii"));
  assert(DOLDetectControllerProfileFromSnapshot(s_gcSnapshot, 0) == DolphinControllerProfiles::ProfileId::MarioKartWii);
  // Switching to Super Mario Galaxy cleanly restores Standard on BOTH without changing extension.
  assert(ApplyPreload(@"RMGP01", @"Super Mario Galaxy"));
  assert(DOLDetectControllerProfileFromSnapshot(s_wiiSnapshot, 0) == DolphinControllerProfiles::ProfileId::StandardPhysical);
  assert(DOLDetectControllerProfileFromSnapshot(s_gcSnapshot, 0) == DolphinControllerProfiles::ProfileId::StandardPhysical);
  assert([s_wiiSnapshot[@"extensions"][2][@"selected"] boolValue]);
  // Explicit user choice of Standard on Mario Kart Wii is never overwritten by auto-preload.
  DOLRecordExplicitControllerProfileChoice(@"RMCP01", @"Mario Kart Wii", @"standard_physical");
  assert(!ApplyPreload(@"RMCP01", @"Mario Kart Wii"));
  assert(DOLDetectControllerProfileFromSnapshot(s_wiiSnapshot, 0) == DolphinControllerProfiles::ProfileId::StandardPhysical);
  assert(DOLDetectControllerProfileFromSnapshot(s_gcSnapshot, 0) == DolphinControllerProfiles::ProfileId::StandardPhysical);

  // 6. One-time v2 -> v3 migration upgrades Mario Kart Wii (including stale Nunchuk Z = L Trigger
  //    or prior "custom"), then honors subsequent explicit "custom" on v3.
  [NSUserDefaults.standardUserDefaults setInteger:2 forKey:@"NeoStation.Dolphin.ControllerProfile.MigrationVersion"];
  DOLRecordExplicitControllerProfileChoice(@"RMCP01", @"Mario Kart Wii", @"custom");
  s_wiiSnapshot = MakeWiiSnapshot(@"MFi/0/Xbox Wireless Controller", YES, 1);
  s_gcSnapshot = MakeGCSnapshot(@"MFi/0/Xbox Wireless Controller", YES);
  assert(ApplyPreload(@"RMCP01", @"Mario Kart Wii"));
  assert([Expr(s_wiiSnapshot, @"Extension/Nunchuk/Buttons/Z") isEqual:@"`L Shoulder` | `Button X`"]);
  assert(DOLDetectControllerProfileFromSnapshot(s_wiiSnapshot, 0) == DolphinControllerProfiles::ProfileId::MarioKartWii);
  assert(DOLDetectControllerProfileFromSnapshot(s_gcSnapshot, 0) == DolphinControllerProfiles::ProfileId::MarioKartWii);
  // Subsequent explicit "custom" on v3 is respected and never overwritten.
  DOLRecordExplicitControllerProfileChoice(@"RMCP01", @"Mario Kart Wii", @"custom");
  s_wiiSnapshot = MakeWiiSnapshot(@"MFi/0/Xbox Wireless Controller", YES, 1);
  assert(!ApplyPreload(@"RMCP01", @"Mario Kart Wii"));

  [NSUserDefaults.standardUserDefaults removeObjectForKey:@"NeoStation.Dolphin.ControllerProfile.PerGame"];
  [NSUserDefaults.standardUserDefaults removeObjectForKey:@"NeoStation.Dolphin.ControllerProfile.AutoPreloaded"];
  [NSUserDefaults.standardUserDefaults removeObjectForKey:@"NeoStation.Dolphin.ControllerProfile.MigrationVersion"];
  std::cout << "PASS: DolphinControllerProfiles dual GC+Wii transaction, Classic preservation, preloading, migration, and rollback\n";
  return 0;
} }
