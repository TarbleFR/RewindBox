// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <cassert>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include "../packages/dolphin_internal_bridge/ios/Classes/TouchController/DolphinControllerProfiles.h"

static NSMutableDictionary* s_snapshot;
static NSMutableArray<NSDictionary*>* s_requests;
static int s_failApply;
static int s_runtimeMarker;

extern "C" char* neostation_dolphin_menu_snapshot(int32_t wii, int32_t slot) {
  assert(dispatch_get_specific(&s_runtimeMarker) == &s_runtimeMarker);
  assert(wii == 1 && slot >= 0 && slot <= 3);
  if (!s_snapshot) return nullptr;
  NSData* data = [NSJSONSerialization dataWithJSONObject:s_snapshot options:0 error:nil];
  return strdup([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding].UTF8String);
}

extern "C" int32_t neostation_dolphin_menu_apply(const char* text) {
  assert(dispatch_get_specific(&s_runtimeMarker) == &s_runtimeMarker);
  NSDictionary* request = [NSJSONSerialization JSONObjectWithData:
      [[NSString stringWithUTF8String:text] dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
  [s_requests addObject:request];
  if (s_failApply > 0 && --s_failApply == 0) return 0;
  NSString* kind = request[@"kind"];
  if ([kind isEqual:@"device"]) {
    s_snapshot[@"device"] = request[@"device"];
    return 1;
  }
  if ([kind isEqual:@"extension"]) {
    NSInteger target = [request[@"index"] integerValue];
    for (NSMutableDictionary* ext in s_snapshot[@"extensions"])
      ext[@"selected"] = @([ext[@"index"] integerValue] == target);
    return 1;
  }
  if ([kind isEqual:@"binding"]) {
    for (NSMutableDictionary* c in s_snapshot[@"controls"])
      if ([c[@"id"] isEqual:request[@"id"]]) c[@"expression"] = request[@"expression"];
    return 1;
  }
  return 0;
}

static NSMutableDictionary* MakeSnapshot(NSString* device, BOOL hasXbox, NSInteger extIndex) {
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
    @[@"Extension/Classic/Triggers/R", @"`R Trigger`"],
    @[@"Extension/Classic/D-Pad/Up", @"`D-Pad Up`"],
  ];
  for (NSArray* p in pairs) [controls addObject:[@{@"id": p[0], @"expression": p[1]} mutableCopy]];
  NSMutableArray* devices = [NSMutableArray arrayWithObject:@{@"name": @"iOS/4/Touchscreen", @"inputs": @[]}];
  if (hasXbox) [devices addObject:@{@"name": @"MFi/0/Xbox Wireless Controller", @"inputs": @[]}];
  NSMutableArray* exts = [NSMutableArray arrayWithObjects:
      [@{@"group": @"Extension", @"index": @0, @"name": @"None", @"selected": @(extIndex == 0)} mutableCopy],
      [@{@"group": @"Extension", @"index": @1, @"name": @"Nunchuk", @"selected": @(extIndex == 1)} mutableCopy],
      [@{@"group": @"Extension", @"index": @2, @"name": @"Classic", @"selected": @(extIndex == 2)} mutableCopy],
      nil];
  return [@{@"device": device, @"controls": controls, @"devices": devices, @"extensions": exts} mutableCopy];
}

static NSString* Expr(NSString* cid) {
  for (NSDictionary* c in s_snapshot[@"controls"])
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

int main() { @autoreleasepool {
  s_runtime = dispatch_queue_create("test.dolphin.profile.runtime", DISPATCH_QUEUE_SERIAL);
  dispatch_queue_set_specific(s_runtime, &s_runtimeMarker, &s_runtimeMarker, nullptr);

  // 1. Auto-switches from Touch to Xbox MFi, selects Nunchuk, applies Mario Kart Wii Xbox bindings, preserves IR & touch shake.
  s_requests = [NSMutableArray new]; s_failApply = 0;
  s_snapshot = MakeSnapshot(@"iOS/4/Touchscreen", YES, 0);
  assert(Apply(@{@"kind": @"controllerProfile", @"profile": @"mkwii_xbox", @"wii": @YES, @"slot": @0}));
  assert([s_snapshot[@"device"] isEqual:@"MFi/0/Xbox Wireless Controller"]);
  assert([s_snapshot[@"extensions"][1][@"selected"] boolValue]);
  assert([Expr(@"Buttons/B") isEqual:@"`R Shoulder` | `Button B`"]);
  assert([Expr(@"Buttons/-") isEqual:@"`L Stick`"]);
  assert([Expr(@"Shake/X") isEqual:@"(`Options`) | `iOS/4/Touchscreen:Button 132`"]);
  assert([Expr(@"Extension/Classic/Triggers/R") isEqual:@"`R Shoulder` | `R Trigger`"]);
  assert([Expr(@"Extension/Classic/D-Pad/Up") isEqual:@"`D-Pad Up` | `Options`"]);
  assert([Expr(@"IR/Up") isEqual:@"(`R Stick Y+`) | `iOS/4/Touchscreen:Axis 112`"]);
  assert(DOLDetectControllerProfileFromSnapshot(s_snapshot, 0) == DolphinControllerProfiles::ProfileId::MarioKartWiiXbox);

  // 2. Refuses cleanly when no MFi controller is connected (never touches Touch profile).
  s_requests = [NSMutableArray new]; s_failApply = 0;
  s_snapshot = MakeSnapshot(@"iOS/4/Touchscreen", NO, 1);
  assert(!Apply(@{@"kind": @"controllerProfile", @"profile": @"mkwii_xbox", @"wii": @YES, @"slot": @0}));
  assert(s_requests.count == 0);

  // 3. Full rollback when a binding write fails partway through.
  s_requests = [NSMutableArray new]; s_failApply = 4;
  s_snapshot = MakeSnapshot(@"MFi/0/Xbox Wireless Controller", YES, 2);
  assert(!Apply(@{@"kind": @"controllerProfile", @"profile": @"mkwii_xbox", @"wii": @YES, @"slot": @0}));
  assert([s_snapshot[@"extensions"][2][@"selected"] boolValue]);
  assert([Expr(@"Buttons/B") isEqual:@"`Button B`"]);
  assert([Expr(@"Shake/X") isEqual:@"(`R Shoulder`) | `iOS/4/Touchscreen:Button 132`"]);

  std::cout << "PASS: DolphinControllerProfiles runtime transaction, auto-device/extension, and rollback\n";
  return 0;
} }
