// SPDX-License-Identifier: GPL-3.0-or-later
#include <cassert>
#include <iostream>
#include <map>
#include <string>
#include <vector>
#include "../packages/dolphin_internal_bridge/ios/Classes/TouchController/DolphinControllerProfiles.h"

static std::map<std::string, std::string> ToMap(
    const std::vector<std::pair<std::string, std::string>>& bindings) {
  std::map<std::string, std::string> out;
  for (const auto& [k, v] : bindings) out[k] = v;
  return out;
}

int main() {
  using namespace DolphinControllerProfiles;

  assert(ParseProfileKey("mkwii") == ProfileId::MarioKartWii);
  assert(ParseProfileKey("mkwii_xbox") == ProfileId::MarioKartWii);
  assert(ParseProfileKey("standard_physical") == ProfileId::StandardPhysical);
  assert(ParseProfileKey("unknown") == ProfileId::Custom);
  assert(std::string(ProfileKey(ProfileId::MarioKartWii)) == "mkwii");
  assert(std::string(ProfileKey(ProfileId::StandardPhysical)) == "standard_physical");

  // Brand-agnostic physical controller selection: keep active MFi, else first MFi, never Touch.
  assert(PreferredPhysicalDevice("MFi/0/DualSense", {"MFi/0/Xbox Wireless Controller"}) == "MFi/0/DualSense");
  assert(PreferredPhysicalDevice("iOS/4/Touchscreen",
      {"iOS/4/Touchscreen", "MFi/0/DualSense", "MFi/1/Xbox Wireless Controller"}) == "MFi/0/DualSense");
  assert(PreferredPhysicalDevice("iOS/4/Touchscreen", {"iOS/4/Touchscreen", "MFi/0/Gamepad"}) == "MFi/0/Gamepad");
  assert(PreferredPhysicalDevice("iOS/4/Touchscreen", {"iOS/4/Touchscreen"}).empty());

  // Extension preservation: never switch away from Nunchuk or Classic Controller mid-game.
  assert(std::string(TargetExtensionForProfile(ProfileId::MarioKartWii, "None")) == "Nunchuk");
  assert(std::string(TargetExtensionForProfile(ProfileId::MarioKartWii, "")) == "Nunchuk");
  assert(std::string(TargetExtensionForProfile(ProfileId::MarioKartWii, "Nunchuk")).empty());
  assert(std::string(TargetExtensionForProfile(ProfileId::MarioKartWii, "Classic")).empty());
  assert(std::string(TargetExtensionForProfile(ProfileId::MarioKartWii, "Classic Controller")).empty());
  assert(std::string(TargetExtensionForProfile(ProfileId::StandardPhysical, "Classic Controller")).empty());

  // Preloaded game matching: all Mario Kart Wii regions/titles match; other games stay Custom.
  assert(RecommendedProfileForGame("RMCP01", "Some Title") == ProfileId::MarioKartWii);
  assert(RecommendedProfileForGame("rmce01", "") == ProfileId::MarioKartWii);
  assert(RecommendedProfileForGame("", "Mario Kart Wii (Europe)") == ProfileId::MarioKartWii);
  assert(RecommendedProfileForGame("RMGP01", "Super Mario Galaxy") == ProfileId::Custom);

  // Generic Mario Kart Wii profile (Player 1): RB/RT/LT/B -> Buttons/B & Classic R (drift), Select -> Shake X/Y/Z & Classic D-Pad Up.
  const auto mkP1 = ToMap(BindingsForProfile(ProfileId::MarioKartWii, 0));
  assert(mkP1.at("Buttons/A") == "`Button A`");
  assert(mkP1.at("Buttons/B") == "`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25) | `Button B`");
  assert(mkP1.at("Buttons/-") == "`L Stick`");
  assert(mkP1.at("Buttons/+") == "`Menu`");
  assert(mkP1.at("Shake/X") == "(`Options`) | `iOS/4/Touchscreen:Button 132`");
  assert(mkP1.at("Shake/Y") == "(`Options`) | `iOS/4/Touchscreen:Button 133`");
  assert(mkP1.at("Shake/Z") == "(`Options`) | `iOS/4/Touchscreen:Button 134`");
  assert(mkP1.at("Extension/Nunchuk/Buttons/Z") == "`L Shoulder` | `Button X`");
  assert(mkP1.at("Extension/Nunchuk/Buttons/C") == "`Button Y` | `R Stick`");
  assert(mkP1.at("Extension/Classic/Triggers/L") == "`L Shoulder` | `Button X`");
  assert(mkP1.at("Extension/Classic/Triggers/R") == "`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25)");
  assert(mkP1.at("Extension/Classic/Triggers/R-Analog") == "`R Shoulder` | `R Trigger` | `L Trigger`");
  assert(mkP1.at("Extension/Classic/D-Pad/Up") == "`D-Pad Up` | `Options`");
  // Pointer IR is never overwritten by the profile.
  assert(mkP1.count("IR/Up") == 0 && mkP1.count("IR/Down") == 0);

  // GameCube Port 1 Mario Kart Wii profile: RB/RT/LT (>0.25) -> Triggers/R (drift), LB/X -> Triggers/L (item), Select -> D-Pad/Up (trick/wheelie), Y/R Stick -> Z (rear view).
  const auto mkGC = ToMap(GCBindingsForProfile(ProfileId::MarioKartWii, 0));
  assert(HasRequiredGCControls(mkGC));
  assert(mkGC.at("Triggers/R") == "`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25)");
  assert(mkGC.at("Triggers/R-Analog") == "`R Trigger` | `L Trigger` | `R Shoulder`");
  assert(mkGC.at("Triggers/L") == "`L Shoulder` | `Button X`");
  assert(mkGC.at("D-Pad/Up") == "`D-Pad Up` | `Options`");
  assert(mkGC.at("Buttons/Z") == "`Button Y` | `R Stick`");
  assert(DetectActiveGCProfile("MFi/0/Xbox Wireless Controller", mkGC, 0) == ProfileId::MarioKartWii);
  assert(DetectActiveProfile("MFi/0/Xbox Wireless Controller", mkGC, 0) == ProfileId::MarioKartWii);

  const auto stdGC = ToMap(GCBindingsForProfile(ProfileId::StandardPhysical, 0));
  assert(stdGC.at("Triggers/R") == "`R Trigger` > 0.25");
  assert(stdGC.at("Triggers/L") == "`L Trigger` > 0.25");
  assert(stdGC.at("Buttons/Z") == "`R Shoulder`");
  assert(DetectActiveProfile("MFi/0/DualSense", stdGC, 0) == ProfileId::StandardPhysical);

  // Player 2 gets pure Options on Shake without Player 1 touch buttons.
  const auto mkP2 = ToMap(BindingsForProfile(ProfileId::MarioKartWii, 1));
  assert(mkP2.at("Shake/X") == "`Options`");
  assert(mkP2.at("Shake/Y") == "`Options`");
  assert(mkP2.at("Shake/Z") == "`Options`");

  // Detection round-trip, including stale Nunchuk Z = L Trigger conflict detection.
  assert(DetectActiveProfile("MFi/0/DualSense", mkP1, 0) == ProfileId::MarioKartWii);
  assert(DetectActiveProfile("MFi/0/Xbox Wireless Controller", mkP2, 1) == ProfileId::MarioKartWii);
  assert(DetectActiveProfile("iOS/4/Touchscreen", mkP1, 0) == ProfileId::Custom);
  auto staleZ = mkP1;
  staleZ["Extension/Nunchuk/Buttons/Z"] = "`MFi/0/Xbox Wireless Controller:L Trigger`";
  assert(DetectActiveProfile("MFi/0/Xbox Wireless Controller", staleZ, 0) == ProfileId::Custom);

  // Xbox Series X reverse-mapper expression helpers.
  const std::string driftExpr = "`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25) | `Button B`";
  assert(ExpressionContainsInput(driftExpr, "R Shoulder"));
  assert(ExpressionContainsInput(driftExpr, "R Trigger"));
  assert(ExpressionContainsInput(driftExpr, "L Trigger"));
  assert(ExpressionContainsInput(driftExpr, "Button B"));
  assert(!ExpressionContainsInput(driftExpr, "Button A"));
  assert(ExpressionContainsInput("`MFi/0/Xbox Wireless Controller:L Trigger`", "L Trigger"));
  assert(!ExpressionContainsInput("`L Stick Y+`", "L Stick"));
  assert(ExpressionContainsInput("`L Stick`", "L Stick"));
  assert(!ExpressionContainsInput("`iOS/4/Touchscreen:Button 132`", "Button 132"));

  const std::string addedRt = ExpressionWithAddedInput("", "R Trigger", "", true);
  assert(addedRt == "`R Trigger` > 0.25");
  const std::string addedBoth = ExpressionWithAddedInput(addedRt, "L Trigger", "", true);
  assert(addedBoth == "(`R Trigger` > 0.25) | (`L Trigger` > 0.25)");
  assert(ExpressionWithAddedInput(addedBoth, "R Trigger", "", true) == addedBoth);
  const std::string removedRt = ExpressionWithRemovedInput(addedBoth, "R Trigger");
  assert(removedRt == "`L Trigger` > 0.25");
  assert(ExpressionWithRemovedInput(removedRt, "L Trigger").empty());
  const std::string keepTouch = ExpressionWithRemovedInput("(`R Stick Y+`) | `iOS/4/Touchscreen:Axis 112`", "R Stick Y+");
  assert(keepTouch == "`iOS/4/Touchscreen:Axis 112`");

  // Standard physical profile restores RB -> Shake and B -> B, Options -> -.
  const auto stdP1 = ToMap(BindingsForProfile(ProfileId::StandardPhysical, 0));
  assert(stdP1.at("Buttons/B") == "`Button B`");
  assert(stdP1.at("Buttons/-") == "`Options`");
  assert(stdP1.at("Shake/X") == "(`R Shoulder`) | `iOS/4/Touchscreen:Button 132`");
  assert(DetectActiveProfile("MFi/0/DualSense", stdP1, 0) == ProfileId::StandardPhysical);

  std::cout << "PASS: DolphinControllerProfiles C++ policy (generic preloaded Mario Kart Wii + Xbox expression helpers)\n";
  return 0;
}
