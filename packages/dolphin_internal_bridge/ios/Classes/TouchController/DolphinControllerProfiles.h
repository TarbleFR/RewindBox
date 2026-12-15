// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <algorithm>
#include <cctype>
#include <map>
#include <stdint.h>
#include <string>
#include <utility>
#include <vector>
#include "DolphinShakeAssignment.h"

// Preset physical-controller profiles for Wii Remote sessions, written through
// the donor's existing menu snapshot/apply C ABI without modifying DolphinCore.
// Header-only policy: the in-game menu and portable tests use it without linking.
namespace DolphinControllerProfiles {

enum class ProfileId {
  Custom = 0,
  MarioKartWii = 1,
  StandardPhysical = 2,
};

inline const char* ProfileKey(ProfileId id) {
  switch (id) {
    case ProfileId::MarioKartWii: return "mkwii";
    case ProfileId::StandardPhysical: return "standard_physical";
    case ProfileId::Custom: return "custom";
  }
  return "custom";
}

inline ProfileId ParseProfileKey(const std::string& key) {
  if (key == "mkwii" || key == "mkwii_xbox") return ProfileId::MarioKartWii;
  if (key == "standard_physical") return ProfileId::StandardPhysical;
  return ProfileId::Custom;
}

inline bool IsPhysicalDeviceName(const std::string& device) {
  return device.rfind("MFi/", 0) == 0;
}

inline std::string LowerAscii(const std::string& text) {
  std::string out = text;
  std::transform(out.begin(), out.end(), out.begin(), [](unsigned char ch) {
    return static_cast<char>(std::tolower(ch));
  });
  return out;
}

inline std::string UpperAscii(const std::string& text) {
  std::string out = text;
  std::transform(out.begin(), out.end(), out.begin(), [](unsigned char ch) {
    return static_cast<char>(std::toupper(ch));
  });
  return out;
}

// Keep the active physical MFi controller when already selected; otherwise pick
// the first connected MFi device (brand-agnostic: works for Xbox, PlayStation,
// Switch Pro, Backbone, and any generic MFi gamepad). Never touches Touch.
inline std::string PreferredPhysicalDevice(const std::string& current,
                                           const std::vector<std::string>& devices) {
  if (IsPhysicalDeviceName(current)) return current;
  for (const auto& name : devices) {
    if (IsPhysicalDeviceName(name)) return name;
  }
  return {};
}

// Multi-controller safe overload: never steals an MFi device owned by another player slot.
inline std::string PreferredPhysicalDevice(const std::string& current,
                                           const std::vector<std::string>& devices,
                                           const std::vector<std::string>& excludedDevices) {
  auto isExcluded = [&](const std::string& candidate) {
    return std::find(excludedDevices.begin(), excludedDevices.end(), candidate) != excludedDevices.end();
  };
  if (IsPhysicalDeviceName(current) && !isExcluded(current)) {
    if (devices.empty() ||
        std::find(devices.begin(), devices.end(), current) != devices.end()) {
      return current;
    }
  }
  for (const auto& name : devices) {
    if (IsPhysicalDeviceName(name) && !isExcluded(name)) return name;
  }
  return {};
}

inline bool IsGamepadFriendlyExtension(const std::string& extension) {
  const std::string lower = LowerAscii(DolphinShakeAssignment::Detail::Trim(extension));
  return lower == "nunchuk" || lower == "classic" || lower == "classic controller";
}

// Never switch away from Nunchuk or Classic Controller mid-game: Wii games such
// as Mario Kart Wii lock gameplay and ask to reconnect the previous controller
// if the emulated extension changes mid-session. Only attach Nunchuk when the
// current extension is None (bare sideways Wii Remote) or an instrument.
inline const char* TargetExtensionForProfile(ProfileId id, const std::string& currentExtension) {
  if (id == ProfileId::Custom) return "";
  if (IsGamepadFriendlyExtension(currentExtension)) return "";
  return "Nunchuk";
}

// Preloaded built-in profile recommendation for the current Wii game.
inline ProfileId RecommendedProfileForGame(const std::string& gameId,
                                           const std::string& gameTitle) {
  const std::string id = UpperAscii(DolphinShakeAssignment::Detail::Trim(gameId));
  if (id.size() >= 3 && id.rfind("RMC", 0) == 0)
    return ProfileId::MarioKartWii;
  const std::string title = LowerAscii(DolphinShakeAssignment::Detail::Trim(gameTitle));
  if (title.find("mario kart wii") != std::string::npos ||
      title.find("mariokartwii") != std::string::npos)
    return ProfileId::MarioKartWii;
  return ProfileId::Custom;
}

inline std::string NormalizedGameProfileKey(const std::string& gameId,
                                            const std::string& gameTitle) {
  const std::string id = UpperAscii(DolphinShakeAssignment::Detail::Trim(gameId));
  if (!id.empty()) return id;
  return LowerAscii(DolphinShakeAssignment::Detail::Trim(gameTitle));
}

// Control bindings written for a Wii physical controller profile.
// IR/* is deliberately untouched so Wii pointer / Player 1 touch IR stays intact.
inline std::vector<std::pair<std::string, std::string>> BindingsForProfile(ProfileId id, int slot) {
  std::vector<std::pair<std::string, std::string>> out;
  if (!DolphinShakeAssignment::ValidSlot(slot)) return out;

  if (id == ProfileId::MarioKartWii) {
    // Generic Mario Kart Wii profile for any physical MFi gamepad (Xbox, PlayStation,
    // Switch Pro, Backbone, etc.), working identically in Nunchuk, Classic, or GameCube mode:
    //   RB / RT / LT / B -> Buttons/B & Classic R (Drift / Hop — responsive > 25% trigger click)
    //   Select / Share (Options) -> Shake X/Y/Z & Classic D-Pad Up (Trick jump / Wheelie / Shake)
    //   A / Cross -> Accelerate, LB / X -> Item, Y / R Stick -> Look behind, L Stick -> Steer, Start -> Pause (+)
    out = {
      {"Buttons/A", "`Button A`"},
      {"Buttons/B", "`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25) | `Button B`"},
      {"Buttons/1", "`Button X`"},
      {"Buttons/2", "`Button Y`"},
      {"Buttons/-", "`L Stick`"},
      {"Buttons/+", "`Menu`"},
      {"Buttons/Home", "`Home`"},
      {"D-Pad/Up", "`D-Pad Up`"},
      {"D-Pad/Down", "`D-Pad Down`"},
      {"D-Pad/Left", "`D-Pad Left`"},
      {"D-Pad/Right", "`D-Pad Right`"},
      {"Shake/X", DolphinShakeAssignment::Compose("`Options`", slot, 0)},
      {"Shake/Y", DolphinShakeAssignment::Compose("`Options`", slot, 1)},
      {"Shake/Z", DolphinShakeAssignment::Compose("`Options`", slot, 2)},
      {"Extension/Nunchuk/Buttons/C", "`Button Y` | `R Stick`"},
      {"Extension/Nunchuk/Buttons/Z", "`L Shoulder` | `Button X`"},
      {"Extension/Nunchuk/Stick/Up", "`L Stick Y+`"},
      {"Extension/Nunchuk/Stick/Down", "`L Stick Y-`"},
      {"Extension/Nunchuk/Stick/Left", "`L Stick X-`"},
      {"Extension/Nunchuk/Stick/Right", "`L Stick X+`"},
      // Classic Controller bindings in case the player switches Extension to Classic:
      //   RB / RT / LT -> Classic R (Drift / Hop), LB / X -> Classic L (Item), Y / R Stick -> Rear view, Select / D-Pad Up -> Trick / Wheelie.
      {"Extension/Classic/Buttons/A", "`Button A`"},
      {"Extension/Classic/Buttons/B", "`Button B`"},
      {"Extension/Classic/Buttons/X", "`Button X`"},
      {"Extension/Classic/Buttons/Y", "`Button Y`"},
      {"Extension/Classic/Buttons/+", "`Menu`"},
      {"Extension/Classic/Buttons/-", "`L Stick`"},
      {"Extension/Classic/Buttons/Home", "`Home`"},
      {"Extension/Classic/Buttons/ZL", "`Button Y` | `R Stick`"},
      {"Extension/Classic/Buttons/ZR", "`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25)"},
      {"Extension/Classic/Triggers/L", "`L Shoulder` | `Button X`"},
      {"Extension/Classic/Triggers/L-Analog", "`L Shoulder` | `Button X`"},
      {"Extension/Classic/Triggers/R", "`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25)"},
      {"Extension/Classic/Triggers/R-Analog", "`R Shoulder` | `R Trigger` | `L Trigger`"},
      {"Extension/Classic/D-Pad/Up", "`D-Pad Up` | `Options`"},
      {"Extension/Classic/D-Pad/Down", "`D-Pad Down`"},
      {"Extension/Classic/D-Pad/Left", "`D-Pad Left`"},
      {"Extension/Classic/D-Pad/Right", "`D-Pad Right`"},
      {"Extension/Classic/Left Stick/Up", "`L Stick Y+`"},
      {"Extension/Classic/Left Stick/Down", "`L Stick Y-`"},
      {"Extension/Classic/Left Stick/Left", "`L Stick X-`"},
      {"Extension/Classic/Left Stick/Right", "`L Stick X+`"},
      {"Extension/Classic/Right Stick/Up", "`R Stick Y+`"},
      {"Extension/Classic/Right Stick/Down", "`R Stick Y-`"},
      {"Extension/Classic/Right Stick/Left", "`R Stick X-`"},
      {"Extension/Classic/Right Stick/Right", "`R Stick X+`"},
    };
  } else if (id == ProfileId::StandardPhysical) {
    // Stock DolphiniOS Physical Controller + NeoStation Classic defaults.
    out = {
      {"Buttons/A", "`Button A`"},
      {"Buttons/B", "`Button B`"},
      {"Buttons/1", "`Button X`"},
      {"Buttons/2", "`Button Y`"},
      {"Buttons/-", "`Options`"},
      {"Buttons/+", "`Menu`"},
      {"Buttons/Home", "`Home`"},
      {"D-Pad/Up", "`D-Pad Up`"},
      {"D-Pad/Down", "`D-Pad Down`"},
      {"D-Pad/Left", "`D-Pad Left`"},
      {"D-Pad/Right", "`D-Pad Right`"},
      {"Shake/X", DolphinShakeAssignment::Compose("`R Shoulder`", slot, 0)},
      {"Shake/Y", DolphinShakeAssignment::Compose("`R Shoulder`", slot, 1)},
      {"Shake/Z", DolphinShakeAssignment::Compose("`R Shoulder`", slot, 2)},
      {"Extension/Nunchuk/Buttons/C", "`L Shoulder`"},
      {"Extension/Nunchuk/Buttons/Z", "`L Trigger` > 0.25"},
      {"Extension/Nunchuk/Stick/Up", "`L Stick Y+`"},
      {"Extension/Nunchuk/Stick/Down", "`L Stick Y-`"},
      {"Extension/Nunchuk/Stick/Left", "`L Stick X-`"},
      {"Extension/Nunchuk/Stick/Right", "`L Stick X+`"},
      {"Extension/Classic/Buttons/A", "`Button A`"},
      {"Extension/Classic/Buttons/B", "`Button B`"},
      {"Extension/Classic/Buttons/X", "`Button X`"},
      {"Extension/Classic/Buttons/Y", "`Button Y`"},
      {"Extension/Classic/Buttons/+", "`Menu`"},
      {"Extension/Classic/Buttons/-", "`Options`"},
      {"Extension/Classic/Buttons/Home", "`Home`"},
      {"Extension/Classic/Buttons/ZL", "`L Shoulder`"},
      {"Extension/Classic/Buttons/ZR", "`R Shoulder`"},
      {"Extension/Classic/Triggers/L", "`L Trigger` > 0.25"},
      {"Extension/Classic/Triggers/L-Analog", "`L Trigger`"},
      {"Extension/Classic/Triggers/R", "`R Trigger` > 0.25"},
      {"Extension/Classic/Triggers/R-Analog", "`R Trigger`"},
      {"Extension/Classic/D-Pad/Up", "`D-Pad Up`"},
      {"Extension/Classic/D-Pad/Down", "`D-Pad Down`"},
      {"Extension/Classic/D-Pad/Left", "`D-Pad Left`"},
      {"Extension/Classic/D-Pad/Right", "`D-Pad Right`"},
      {"Extension/Classic/Left Stick/Up", "`L Stick Y+`"},
      {"Extension/Classic/Left Stick/Down", "`L Stick Y-`"},
      {"Extension/Classic/Left Stick/Left", "`L Stick X-`"},
      {"Extension/Classic/Left Stick/Right", "`L Stick X+`"},
      {"Extension/Classic/Right Stick/Up", "`R Stick Y+`"},
      {"Extension/Classic/Right Stick/Down", "`R Stick Y-`"},
      {"Extension/Classic/Right Stick/Left", "`R Stick X-`"},
      {"Extension/Classic/Right Stick/Right", "`R Stick X+`"},
    };
  }
  return out;
}

// Control bindings written for GameCube Port 1..4 (`GCPad`, wii = 0).
// Mario Kart Wii defaults to GameCube Port 1 whenever a GameCube pad is connected,
// so applying the profile to BOTH GCPad and Wiimote guarantees the bindings work in-game
// regardless of which controller mode the game selects.
inline std::vector<std::pair<std::string, std::string>> GCBindingsForProfile(ProfileId id, int slot) {
  std::vector<std::pair<std::string, std::string>> out;
  if (!DolphinShakeAssignment::ValidSlot(slot)) return out;

  if (id == ProfileId::MarioKartWii) {
    // GameCube layout for Mario Kart Wii on any physical MFi gamepad:
    //   RB / RT / LT -> Triggers/R (Hop / Drift — responsive digital trigger at > 25%)
    //   LB / X -> Triggers/L (Use / Hold item)
    //   Select / Share (Options) & D-Pad Up -> D-Pad/Up (Trick jump / Wheelie)
    //   Y / R Stick -> Buttons/Z (Look behind)
    //   A -> Accelerate, B -> Brake / Reverse, Start -> Pause
    out = {
      {"Buttons/A", "`Button A`"},
      {"Buttons/B", "`Button B`"},
      {"Buttons/X", "`Button X`"},
      {"Buttons/Y", "`Button Y`"},
      {"Buttons/Z", "`Button Y` | `R Stick`"},
      {"Buttons/Start", "`Menu`"},
      {"Triggers/L", "`L Shoulder` | `Button X`"},
      {"Triggers/L-Analog", "`L Shoulder` | `Button X`"},
      {"Triggers/R", "`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25)"},
      {"Triggers/R-Analog", "`R Trigger` | `L Trigger` | `R Shoulder`"},
      {"D-Pad/Up", "`D-Pad Up` | `Options`"},
      {"D-Pad/Down", "`D-Pad Down`"},
      {"D-Pad/Left", "`D-Pad Left`"},
      {"D-Pad/Right", "`D-Pad Right`"},
      {"Main Stick/Up", "`L Stick Y+`"},
      {"Main Stick/Down", "`L Stick Y-`"},
      {"Main Stick/Left", "`L Stick X-`"},
      {"Main Stick/Right", "`L Stick X+`"},
      {"C-Stick/Up", "`R Stick Y+`"},
      {"C-Stick/Down", "`R Stick Y-`"},
      {"C-Stick/Left", "`R Stick X-`"},
      {"C-Stick/Right", "`R Stick X+`"},
    };
  } else if (id == ProfileId::StandardPhysical) {
    // Stock GameCube physical gamepad layout with working digital L/R trigger thresholds.
    out = {
      {"Buttons/A", "`Button A`"},
      {"Buttons/B", "`Button B`"},
      {"Buttons/X", "`Button X`"},
      {"Buttons/Y", "`Button Y`"},
      {"Buttons/Z", "`R Shoulder`"},
      {"Buttons/Start", "`Menu`"},
      {"Triggers/L", "`L Trigger` > 0.25"},
      {"Triggers/L-Analog", "`L Trigger`"},
      {"Triggers/R", "`R Trigger` > 0.25"},
      {"Triggers/R-Analog", "`R Trigger`"},
      {"D-Pad/Up", "`D-Pad Up`"},
      {"D-Pad/Down", "`D-Pad Down`"},
      {"D-Pad/Left", "`D-Pad Left`"},
      {"D-Pad/Right", "`D-Pad Right`"},
      {"Main Stick/Up", "`L Stick Y+`"},
      {"Main Stick/Down", "`L Stick Y-`"},
      {"Main Stick/Left", "`L Stick X-`"},
      {"Main Stick/Right", "`L Stick X+`"},
      {"C-Stick/Up", "`R Stick Y+`"},
      {"C-Stick/Down", "`R Stick Y-`"},
      {"C-Stick/Left", "`R Stick X-`"},
      {"C-Stick/Right", "`R Stick X+`"},
    };
  }
  return out;
}

inline bool HasRequiredCoreControls(const std::map<std::string, std::string>& controls) {
  return controls.count("Buttons/B") > 0 &&
         controls.count("Shake/X") > 0 &&
         controls.count("Shake/Y") > 0 &&
         controls.count("Shake/Z") > 0;
}

inline bool HasRequiredGCControls(const std::map<std::string, std::string>& controls) {
  return controls.count("Buttons/A") > 0 &&
         controls.count("Triggers/L") > 0 &&
         controls.count("Triggers/R") > 0 &&
         controls.count("D-Pad/Up") > 0;
}

inline ProfileId DetectActiveGCProfile(const std::string& device,
                                       const std::map<std::string, std::string>& controls,
                                       int slot) {
  if (!IsPhysicalDeviceName(device) || !DolphinShakeAssignment::ValidSlot(slot))
    return ProfileId::Custom;
  auto findTrimmed = [&](const char* key) -> std::string {
    const auto it = controls.find(key);
    return it == controls.end() ? std::string() : DolphinShakeAssignment::Detail::Trim(it->second);
  };
  const std::string trigR = findTrimmed("Triggers/R");
  const std::string trigL = findTrimmed("Triggers/L");
  const std::string dpadUp = findTrimmed("D-Pad/Up");
  const std::string btnZ = findTrimmed("Buttons/Z");
  if (trigR == "`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25)" &&
      trigL == "`L Shoulder` | `Button X`" &&
      dpadUp == "`D-Pad Up` | `Options`" &&
      btnZ == "`Button Y` | `R Stick`") {
    return ProfileId::MarioKartWii;
  }
  if ((trigR == "`R Trigger` > 0.25" || trigR == "`R Trigger` > 0.35") &&
      (trigL == "`L Trigger` > 0.25" || trigL == "`L Trigger` > 0.35") &&
      dpadUp == "`D-Pad Up`" &&
      btnZ == "`R Shoulder`") {
    return ProfileId::StandardPhysical;
  }
  return ProfileId::Custom;
}

inline ProfileId DetectActiveProfile(const std::string& device,
                                     const std::map<std::string, std::string>& controls,
                                     int slot) {
  if (!IsPhysicalDeviceName(device) || !DolphinShakeAssignment::ValidSlot(slot))
    return ProfileId::Custom;
  // Auto-detect GameCube vs Wii snapshot by checking for Wii Shake controls.
  if (controls.count("Shake/X") == 0 && controls.count("Triggers/R") > 0)
    return DetectActiveGCProfile(device, controls, slot);
  auto findTrimmed = [&](const char* key) -> std::string {
    const auto it = controls.find(key);
    return it == controls.end() ? std::string() : DolphinShakeAssignment::Detail::Trim(it->second);
  };
  const std::string b = findTrimmed("Buttons/B");
  const std::string minus = findTrimmed("Buttons/-");
  const std::string nunchukZ = findTrimmed("Extension/Nunchuk/Buttons/Z");
  const auto shake = DolphinShakeAssignment::Summarize(
      findTrimmed("Shake/X"), findTrimmed("Shake/Y"), findTrimmed("Shake/Z"), slot);
  const bool nunchukZOk = nunchukZ.empty() || nunchukZ == "`L Shoulder` | `Button X`";
  if (!shake.mixed &&
      b == "`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25) | `Button B`" &&
      nunchukZOk &&
      shake.input == "`Options`")
    return ProfileId::MarioKartWii;
  if (!shake.mixed && b == "`Button B`" && minus == "`Options`" && shake.input == "`R Shoulder`")
    return ProfileId::StandardPhysical;
  return ProfileId::Custom;
}

inline bool IsMarioKartWiiGame(const std::string& gameId, const std::string& gameTitle) {
  return RecommendedProfileForGame(gameId, gameTitle) == ProfileId::MarioKartWii;
}

inline std::vector<std::string> SplitOrClauses(const std::string& expr) {
  std::vector<std::string> out;
  std::string cur;
  bool inBackticks = false;
  int parenDepth = 0;
  for (char ch : expr) {
    if (ch == '`') inBackticks = !inBackticks;
    else if (!inBackticks && ch == '(') ++parenDepth;
    else if (!inBackticks && ch == ')' && parenDepth > 0) --parenDepth;
    if (!inBackticks && parenDepth == 0 && ch == '|') {
      const std::string t = DolphinShakeAssignment::Detail::Trim(cur);
      if (!t.empty()) out.push_back(t);
      cur.clear();
    } else {
      cur.push_back(ch);
    }
  }
  const std::string t = DolphinShakeAssignment::Detail::Trim(cur);
  if (!t.empty()) out.push_back(t);
  return out;
}

inline std::string ExtractPhysicalInputFromClause(const std::string& clause) {
  std::string s = DolphinShakeAssignment::Detail::Trim(clause);
  while (s.size() > 2 && s.front() == '(' && s.back() == ')') {
    s = DolphinShakeAssignment::Detail::Trim(s.substr(1, s.size() - 2));
  }
  const size_t gt = s.find('>');
  if (gt != std::string::npos) {
    s = DolphinShakeAssignment::Detail::Trim(s.substr(0, gt));
  }
  if (s.size() >= 2 && s.front() == '`' && s.back() == '`') {
    s = DolphinShakeAssignment::Detail::Trim(s.substr(1, s.size() - 2));
  }
  if (s.rfind("iOS/", 0) == 0) return {};
  const size_t colon = s.rfind(':');
  if (colon != std::string::npos && colon + 1 < s.size()) {
    s = DolphinShakeAssignment::Detail::Trim(s.substr(colon + 1));
  }
  return s;
}

inline bool ExpressionContainsInput(const std::string& expr, const std::string& inputName) {
  if (inputName.empty()) return false;
  for (const auto& clause : SplitOrClauses(expr)) {
    if (ExtractPhysicalInputFromClause(clause) == inputName) return true;
  }
  return false;
}

inline std::string FormatPhysicalInputClause(const std::string& inputName,
                                             const std::string& devicePrefix,
                                             bool digitalTrigger,
                                             bool wrapForOr) {
  if (inputName.empty()) return {};
  const std::string token = devicePrefix.empty()
      ? ("`" + inputName + "`")
      : ("`" + devicePrefix + ":" + inputName + "`");
  const bool isTrigger = (inputName == "L Trigger" || inputName == "R Trigger");
  if (digitalTrigger && isTrigger) {
    const std::string cmp = token + " > 0.25";
    return wrapForOr ? ("(" + cmp + ")") : cmp;
  }
  return token;
}

inline std::string ExpressionWithAddedInput(const std::string& expr,
                                            const std::string& inputName,
                                            const std::string& devicePrefix,
                                            bool digitalTrigger) {
  if (inputName.empty()) return expr;
  if (ExpressionContainsInput(expr, inputName)) return expr;
  auto clauses = SplitOrClauses(expr);
  const bool multi = !clauses.empty();
  // Wrap any bare '>' clause before joining with '|' so operator precedence stays explicit.
  if (multi) {
    for (auto& c : clauses) {
      if (c.find('>') != std::string::npos && !(c.size() >= 2 && c.front() == '(' && c.back() == ')')) {
        c = "(" + c + ")";
      }
    }
  }
  clauses.push_back(FormatPhysicalInputClause(inputName, devicePrefix, digitalTrigger, multi));
  std::string out;
  for (size_t i = 0; i < clauses.size(); ++i) {
    if (i > 0) out += " | ";
    out += clauses[i];
  }
  return out;
}

inline std::string ExpressionWithRemovedInput(const std::string& expr,
                                              const std::string& inputName) {
  if (inputName.empty()) return expr;
  std::vector<std::string> kept;
  for (const auto& clause : SplitOrClauses(expr)) {
    if (ExtractPhysicalInputFromClause(clause) != inputName) {
      kept.push_back(clause);
    }
  }
  if (kept.size() == 1) {
    std::string only = kept[0];
    if (only.size() > 2 && only.front() == '(' && only.back() == ')') {
      only = DolphinShakeAssignment::Detail::Trim(only.substr(1, only.size() - 2));
    }
    return only;
  }
  std::string out;
  for (size_t i = 0; i < kept.size(); ++i) {
    if (i > 0) out += " | ";
    out += kept[i];
  }
  return out;
}

}  // namespace DolphinControllerProfiles

#ifdef __OBJC__
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

static inline NSString* DOLControllerProfileKind(void) { return @"controllerProfile"; }

static inline bool DOLIsControllerProfileRequest(id _Nullable request) {
  return [request isKindOfClass:NSDictionary.class] &&
      [((NSDictionary*)request)[@"kind"] isEqual:DOLControllerProfileKind()];
}

static inline BOOL DOLSlotHasPhysicalControllerInSnapshot(NSDictionary* _Nullable snapshot) {
  if (![snapshot isKindOfClass:NSDictionary.class]) return NO;
  id device = snapshot[@"device"];
  return [device isKindOfClass:NSString.class] && [(NSString*)device hasPrefix:@"MFi/"];
}

static inline BOOL DOLHasPhysicalControllerInSnapshot(NSDictionary* _Nullable snapshot) {
  if (![snapshot isKindOfClass:NSDictionary.class]) return NO;
  id device = snapshot[@"device"];
  if ([device isKindOfClass:NSString.class] && [(NSString*)device hasPrefix:@"MFi/"]) return YES;
  id devices = snapshot[@"devices"];
  if ([devices isKindOfClass:NSArray.class]) {
    for (id item in (NSArray*)devices) {
      if (![item isKindOfClass:NSDictionary.class]) continue;
      id name = ((NSDictionary*)item)[@"name"];
      if ([name isKindOfClass:NSString.class] && [(NSString*)name hasPrefix:@"MFi/"]) return YES;
    }
  }
  return NO;
}

static inline DolphinControllerProfiles::ProfileId DOLDetectControllerProfileFromSnapshot(
    NSDictionary* _Nullable snapshot, NSInteger slot) {
  if (![snapshot isKindOfClass:NSDictionary.class] || slot < 0 || slot > 3)
    return DolphinControllerProfiles::ProfileId::Custom;
  id deviceObj = snapshot[@"device"];
  const std::string device = ([deviceObj isKindOfClass:NSString.class] && [(NSString*)deviceObj UTF8String])
      ? std::string([(NSString*)deviceObj UTF8String]) : std::string();
  std::map<std::string, std::string> controls;
  id rawControls = snapshot[@"controls"];
  if ([rawControls isKindOfClass:NSArray.class]) {
    for (id item in (NSArray*)rawControls) {
      if (![item isKindOfClass:NSDictionary.class]) continue;
      id cid = ((NSDictionary*)item)[@"id"];
      id expr = ((NSDictionary*)item)[@"expression"];
      if ([cid isKindOfClass:NSString.class] && [expr isKindOfClass:NSString.class] &&
          [(NSString*)cid UTF8String] && [(NSString*)expr UTF8String]) {
        controls[[(NSString*)cid UTF8String]] = [(NSString*)expr UTF8String];
      }
    }
  }
  return DolphinControllerProfiles::DetectActiveProfile(device, controls, (int)slot);
}

static inline NSString* DOLControllerProfileText(NSString* key, NSString* _Nullable locale) {
  static NSDictionary<NSString*, NSDictionary<NSString*, NSString*>*>* table;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    table = @{
      @"en": @{
        @"row": @"Controller profile",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB: drift · Select: hop / shake · A: accelerate · LB / X: item · Y: rear view (Wii & GC)",
        @"preloadedPrefix": @"Preloaded for this game",
        @"standardTitle": @"Standard Wii controller",
        @"standardSubtitle": @"Default gamepad layout (RB / R1: shake · B: brake / back · Select: -)",
        @"connectController": @"Connect a controller first",
        @"custom": @"Custom",
      },
      @"fr": @{
        @"row": @"Profil de commandes",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB : déraper · Select : sauter / secouer · A : accélérer · LB / X : objet · Y : arrière (Wii & GC)",
        @"preloadedPrefix": @"Préchargé pour ce jeu",
        @"standardTitle": @"Manette Wii standard",
        @"standardSubtitle": @"Réglage par défaut (RB / R1 : secouer · B : freiner / retour · Select : -)",
        @"connectController": @"Connectez d’abord une manette",
        @"custom": @"Personnalisé",
      },
      @"de": @{
        @"row": @"Steuerungsprofil",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB: Driften · Select: Springen / Schütteln · A: Gas · LB / X: Item · Y: Rückblick (Wii & GC)",
        @"preloadedPrefix": @"Für dieses Spiel vorgeladen",
        @"standardTitle": @"Standard-Wii-Controller",
        @"standardSubtitle": @"Standardbelegung (RB / R1: Schütteln · B: Bremsen / Zurück · Select: -)",
        @"connectController": @"Zuerst einen Controller verbinden",
        @"custom": @"Benutzerdefiniert",
      },
      @"es": @{
        @"row": @"Perfil de controles",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB: derrapar · Select: saltar / agitar · A: acelerar · LB / X: objeto · Y: mirar atrás (Wii & GC)",
        @"preloadedPrefix": @"Precargado para este juego",
        @"standardTitle": @"Mando Wii estándar",
        @"standardSubtitle": @"Diseño predeterminado (RB / R1: agitar · B: frenar / atrás · Select: -)",
        @"connectController": @"Conecta primero un mando",
        @"custom": @"Personalizado",
      },
      @"it": @{
        @"row": @"Profilo comandi",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB: derapata · Select: salta / scuoti · A: accelera · LB / X: oggetto · Y: guarda dietro (Wii & GC)",
        @"preloadedPrefix": @"Precaricato per questo gioco",
        @"standardTitle": @"Controller Wii standard",
        @"standardSubtitle": @"Layout predefinito (RB / R1: scuoti · B: frena / indietro · Select: -)",
        @"connectController": @"Collega prima un controller",
        @"custom": @"Personalizzato",
      },
      @"pt": @{
        @"row": @"Perfil de controles",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB: derrapar · Select: saltar / sacudir · A: acelerar · LB / X: item · Y: olhar atrás (Wii & GC)",
        @"preloadedPrefix": @"Pré-carregado para este jogo",
        @"standardTitle": @"Controle Wii padrão",
        @"standardSubtitle": @"Padrão do controle (RB / R1: sacudir · B: frear / voltar · Select: -)",
        @"connectController": @"Conecte primeiro um controle",
        @"custom": @"Personalizado",
      },
      @"ru": @{
        @"row": @"Профиль управления",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB: дрифт · Select: прыжок / встряхнуть · A: газ · LB / X: предмет · Y: назад (Wii и GC)",
        @"preloadedPrefix": @"Предзагружено для этой игры",
        @"standardTitle": @"Стандартный контроллер Wii",
        @"standardSubtitle": @"По умолчанию (RB / R1: встряхивание · B: тормоз / назад · Select: -)",
        @"connectController": @"Сначала подключите контроллер",
        @"custom": @"Пользовательский",
      },
      @"id": @{
        @"row": @"Profil kontrol",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB: drift · Select: lompat / goyangkan · A: gas · LB / X: item · Y: lihat belakang (Wii & GC)",
        @"preloadedPrefix": @"Dimuat otomatis untuk game ini",
        @"standardTitle": @"Kontroler Wii standar",
        @"standardSubtitle": @"Tata letak bawaan (RB / R1: goyangkan · B: rem / kembali · Select: -)",
        @"connectController": @"Hubungkan kontroler terlebih dahulu",
        @"custom": @"Kustom",
      },
      @"ja": @{
        @"row": @"コントローラプロファイル",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB: ドリフト · Select: ジャンプ / 振る · A: アクセル · LB / X: アイテム · Y: 後方確認 (Wii/GC)",
        @"preloadedPrefix": @"このゲーム用に事前読み込み済み",
        @"standardTitle": @"標準 Wii コントローラ",
        @"standardSubtitle": @"標準設定（RB / R1: 振る · B: ブレーキ / 戻る · Select: -）",
        @"connectController": @"先にコントローラを接続してください",
        @"custom": @"カスタム",
      },
      @"ko": @{
        @"row": @"컨트롤러 프로필",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB: 드리프트 · Select: 점프 / 흔들기 · A: 가속 · LB / X: 아이템 · Y: 뒤 보기 (Wii/GC)",
        @"preloadedPrefix": @"이 게임에 미리 로드됨",
        @"standardTitle": @"표준 Wii 컨트롤러",
        @"standardSubtitle": @"기본 배치 (RB / R1: 흔들기 · B: 브레이크 / 뒤로 · Select: -)",
        @"connectController": @"먼저 컨트롤러를 연결하세요",
        @"custom": @"사용자 지정",
      },
      @"zh": @{
        @"row": @"手柄配置文件",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB：漂移 · Select：跳跃 / 摇动 · A：加速 · LB / X：道具 · Y：后视（Wii 与 GC）",
        @"preloadedPrefix": @"已为此游戏预加载",
        @"standardTitle": @"标准 Wii 手柄",
        @"standardSubtitle": @"默认按键（RB / R1：摇动 · B：刹车 / 返回 · Select：-）",
        @"connectController": @"请先连接手柄",
        @"custom": @"自定义",
      },
      @"zh_Hant": @{
        @"row": @"控制器設定檔",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"LT / RT / RB：甩尾 · Select：跳躍 / 搖動 · A：加速 · LB / X：道具 · Y：後視（Wii 與 GC）",
        @"preloadedPrefix": @"已為此遊戲預載",
        @"standardTitle": @"標準 Wii 控制器",
        @"standardSubtitle": @"預設配置（RB / R1：搖動 · B：煞車 / 返回 · Select：-）",
        @"connectController": @"請先連接控制器",
        @"custom": @"自訂",
      },
    };
  });
  NSString* lang = locale.length ? locale : @"en";
  NSDictionary* dict = table[lang] ?: table[[lang componentsSeparatedByString:@"_"].firstObject ?: @"en"] ?: table[@"en"];
  return dict[key] ?: table[@"en"][key] ?: key;
}

// Run these on the Dolphin runtime queue only. They call the donor C ABI inline
// and never dispatch_sync onto that queue.
bool DOLApplyControllerProfileRequestOnRuntime(id _Nullable request);
bool DOLApplyControllerProfileOnRuntime(int32_t slot, NSString* profileKey);
bool DOLApplyPreloadedControllerProfileIfNeededOnRuntime(NSString* _Nullable gameId,
                                                         NSString* _Nullable gameTitle);
void DOLRecordExplicitControllerProfileChoice(NSString* _Nullable gameId,
                                              NSString* _Nullable gameTitle,
                                              NSString* _Nullable choiceKey);
void DOLRecordExplicitControllerProfileChoiceForSlot(NSString* _Nullable gameId,
                                                     NSString* _Nullable gameTitle,
                                                     int32_t slot,
                                                     NSString* _Nullable choiceKey);
NSDictionary* _Nullable DOLReadControllerBindingsDiagnosticsOnRuntime(int32_t slot);
NSDictionary* _Nullable DOLReadMultiSlotControllerDiagnosticsOnRuntime(void);

NS_ASSUME_NONNULL_END
#endif
