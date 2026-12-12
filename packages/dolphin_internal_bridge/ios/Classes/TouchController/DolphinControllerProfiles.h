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
  MarioKartWiiXbox = 1,
  StandardPhysical = 2,
};

inline const char* ProfileKey(ProfileId id) {
  switch (id) {
    case ProfileId::MarioKartWiiXbox: return "mkwii_xbox";
    case ProfileId::StandardPhysical: return "standard_physical";
    case ProfileId::Custom: return "custom";
  }
  return "custom";
}

inline ProfileId ParseProfileKey(const std::string& key) {
  if (key == "mkwii_xbox") return ProfileId::MarioKartWiiXbox;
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

// Keep the active physical MFi controller when already selected; otherwise pick
// an Xbox MFi controller first, falling back to the first connected MFi device.
// Returns empty when no physical controller is available (never touches Touch).
inline std::string PreferredPhysicalDevice(const std::string& current,
                                           const std::vector<std::string>& devices) {
  if (IsPhysicalDeviceName(current)) return current;
  std::string fallback;
  for (const auto& name : devices) {
    if (!IsPhysicalDeviceName(name)) continue;
    if (LowerAscii(name).find("xbox") != std::string::npos) return name;
    if (fallback.empty()) fallback = name;
  }
  return fallback;
}

inline const char* ExtensionNameForProfile(ProfileId id) {
  switch (id) {
    case ProfileId::MarioKartWiiXbox:
    case ProfileId::StandardPhysical:
      return "Nunchuk";
    case ProfileId::Custom:
      return "";
  }
  return "";
}

// Control bindings written for a Wii physical controller profile.
// IR/* is deliberately untouched so Wii pointer / Player 1 touch IR stays intact.
inline std::vector<std::pair<std::string, std::string>> BindingsForProfile(ProfileId id, int slot) {
  std::vector<std::pair<std::string, std::string>> out;
  if (!DolphinShakeAssignment::ValidSlot(slot)) return out;

  if (id == ProfileId::MarioKartWiiXbox) {
    // Mario Kart Wii (Wii Remote + Nunchuk) on Xbox controller:
    //   RB (R Shoulder) -> Buttons/B (Drift / Hop / Brake; Xbox B kept for menu back)
    //   Select (Options) -> Shake X/Y/Z (Trick jump / Wheelie / Shake; Player 1 keeps touch/phone)
    //   A -> Accelerate, LT -> Item (Z), LB -> Look behind (C), L Stick -> Steer, Start -> Pause (+)
    out = {
      {"Buttons/A", "`Button A`"},
      {"Buttons/B", "`R Shoulder` | `Button B`"},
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
      {"Extension/Nunchuk/Buttons/C", "`L Shoulder`"},
      {"Extension/Nunchuk/Buttons/Z", "`L Trigger`"},
      {"Extension/Nunchuk/Stick/Up", "`L Stick Y+`"},
      {"Extension/Nunchuk/Stick/Down", "`L Stick Y-`"},
      {"Extension/Nunchuk/Stick/Left", "`L Stick X-`"},
      {"Extension/Nunchuk/Stick/Right", "`L Stick X+`"},
      // Classic Controller bindings in case the player switches Extension to Classic:
      //   RB / RT -> Classic R (Drift / Hop), Select / D-Pad Up -> Classic D-Pad Up (Trick / Wheelie).
      {"Extension/Classic/Buttons/A", "`Button A`"},
      {"Extension/Classic/Buttons/B", "`Button B`"},
      {"Extension/Classic/Buttons/X", "`Button X`"},
      {"Extension/Classic/Buttons/Y", "`Button Y`"},
      {"Extension/Classic/Buttons/+", "`Menu`"},
      {"Extension/Classic/Buttons/-", "`L Stick`"},
      {"Extension/Classic/Buttons/Home", "`Home`"},
      {"Extension/Classic/Buttons/ZL", "`L Shoulder`"},
      {"Extension/Classic/Buttons/ZR", "`Button X`"},
      {"Extension/Classic/Triggers/L", "`L Trigger`"},
      {"Extension/Classic/Triggers/L-Analog", "`L Trigger`"},
      {"Extension/Classic/Triggers/R", "`R Shoulder` | `R Trigger`"},
      {"Extension/Classic/Triggers/R-Analog", "`R Shoulder` | `R Trigger`"},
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
      {"Extension/Nunchuk/Buttons/Z", "`L Trigger`"},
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
      {"Extension/Classic/Triggers/L", "`L Trigger`"},
      {"Extension/Classic/Triggers/L-Analog", "`L Trigger`"},
      {"Extension/Classic/Triggers/R", "`R Trigger`"},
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

inline bool HasRequiredCoreControls(const std::map<std::string, std::string>& controls) {
  return controls.count("Buttons/B") > 0 &&
         controls.count("Shake/X") > 0 &&
         controls.count("Shake/Y") > 0 &&
         controls.count("Shake/Z") > 0;
}

inline ProfileId DetectActiveProfile(const std::string& device,
                                     const std::map<std::string, std::string>& controls,
                                     int slot) {
  if (!IsPhysicalDeviceName(device) || !DolphinShakeAssignment::ValidSlot(slot))
    return ProfileId::Custom;
  auto findTrimmed = [&](const char* key) -> std::string {
    const auto it = controls.find(key);
    return it == controls.end() ? std::string() : DolphinShakeAssignment::Detail::Trim(it->second);
  };
  const std::string b = findTrimmed("Buttons/B");
  const std::string minus = findTrimmed("Buttons/-");
  const auto shake = DolphinShakeAssignment::Summarize(
      findTrimmed("Shake/X"), findTrimmed("Shake/Y"), findTrimmed("Shake/Z"), slot);
  if (!shake.mixed && b == "`R Shoulder` | `Button B`" && shake.input == "`Options`")
    return ProfileId::MarioKartWiiXbox;
  if (!shake.mixed && b == "`Button B`" && minus == "`Options`" && shake.input == "`R Shoulder`")
    return ProfileId::StandardPhysical;
  return ProfileId::Custom;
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
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB: drift · Select: hop / shake · A: accelerate · LT: item · LB: rear view",
        @"standardTitle": @"Standard Wii controller",
        @"standardSubtitle": @"Default gamepad layout (RB: shake · B: brake / back · Select: -)",
        @"connectController": @"Connect an Xbox or MFi controller first",
        @"custom": @"Custom",
      },
      @"fr": @{
        @"row": @"Profil de commandes",
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB : déraper · Select : sauter / secouer · A : accélérer · LT : objet · LB : arrière",
        @"standardTitle": @"Manette Wii standard",
        @"standardSubtitle": @"Réglage par défaut (RB : secouer · B : freiner / retour · Select : -)",
        @"connectController": @"Connectez d’abord une manette Xbox ou MFi",
        @"custom": @"Personnalisé",
      },
      @"de": @{
        @"row": @"Steuerungsprofil",
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB: Driften · Select: Springen / Schütteln · A: Gas · LT: Item · LB: Rückblick",
        @"standardTitle": @"Standard-Wii-Controller",
        @"standardSubtitle": @"Standardbelegung (RB: Schütteln · B: Bremsen / Zurück · Select: -)",
        @"connectController": @"Zuerst einen Xbox- oder MFi-Controller verbinden",
        @"custom": @"Benutzerdefiniert",
      },
      @"es": @{
        @"row": @"Perfil de controles",
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB: derrapar · Select: saltar / agitar · A: acelerar · LT: objeto · LB: mirar atrás",
        @"standardTitle": @"Mando Wii estándar",
        @"standardSubtitle": @"Diseño predeterminado (RB: agitar · B: frenar / atrás · Select: -)",
        @"connectController": @"Conecta primero un mando Xbox o MFi",
        @"custom": @"Personalizado",
      },
      @"it": @{
        @"row": @"Profilo comandi",
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB: derapata · Select: salta / scuoti · A: accelera · LT: oggetto · LB: guarda dietro",
        @"standardTitle": @"Controller Wii standard",
        @"standardSubtitle": @"Layout predefinito (RB: scuoti · B: frena / indietro · Select: -)",
        @"connectController": @"Collega prima un controller Xbox o MFi",
        @"custom": @"Personalizzato",
      },
      @"pt": @{
        @"row": @"Perfil de controles",
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB: derrapar · Select: saltar / sacudir · A: acelerar · LT: item · LB: olhar atrás",
        @"standardTitle": @"Controle Wii padrão",
        @"standardSubtitle": @"Padrão do controle (RB: sacudir · B: frear / voltar · Select: -)",
        @"connectController": @"Conecte primeiro um controle Xbox ou MFi",
        @"custom": @"Personalizado",
      },
      @"ru": @{
        @"row": @"Профиль управления",
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB: дрифт · Select: прыжок / встряхнуть · A: газ · LT: предмет · LB: назад",
        @"standardTitle": @"Стандартный контроллер Wii",
        @"standardSubtitle": @"По умолчанию (RB: встряхивание · B: тормоз / назад · Select: -)",
        @"connectController": @"Сначала подключите геймпад Xbox или MFi",
        @"custom": @"Пользовательский",
      },
      @"id": @{
        @"row": @"Profil kontrol",
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB: drift · Select: lompat / goyangkan · A: gas · LT: item · LB: lihat belakang",
        @"standardTitle": @"Kontroler Wii standar",
        @"standardSubtitle": @"Tata letak bawaan (RB: goyangkan · B: rem / kembali · Select: -)",
        @"connectController": @"Hubungkan kontroler Xbox atau MFi terlebih dahulu",
        @"custom": @"Kustom",
      },
      @"ja": @{
        @"row": @"コントローラプロファイル",
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB: ドリフト · Select: ジャンプ / 振る · A: アクセル · LT: アイテム · LB: 後方確認",
        @"standardTitle": @"標準 Wii コントローラ",
        @"standardSubtitle": @"標準設定（RB: 振る · B: ブレーキ / 戻る · Select: -）",
        @"connectController": @"先に Xbox または MFi コントローラを接続してください",
        @"custom": @"カスタム",
      },
      @"ko": @{
        @"row": @"컨트롤러 프로필",
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB: 드리프트 · Select: 점프 / 흔들기 · A: 가속 · LT: 아이템 · LB: 뒤 보기",
        @"standardTitle": @"표준 Wii 컨트롤러",
        @"standardSubtitle": @"기본 배치 (RB: 흔들기 · B: 브레이크 / 뒤로 · Select: -)",
        @"connectController": @"먼저 Xbox 또는 MFi 컨트롤러를 연결하세요",
        @"custom": @"사용자 지정",
      },
      @"zh": @{
        @"row": @"手柄配置文件",
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB：漂移 · Select：跳跃 / 摇动 · A：加速 · LT：道具 · LB：后视",
        @"standardTitle": @"标准 Wii 手柄",
        @"standardSubtitle": @"默认按键（RB：摇动 · B：刹车 / 返回 · Select：-）",
        @"connectController": @"请先连接 Xbox 或 MFi 手柄",
        @"custom": @"自定义",
      },
      @"zh_Hant": @{
        @"row": @"控制器設定檔",
        @"mkwiiXboxTitle": @"Mario Kart Wii — Xbox",
        @"mkwiiXboxSubtitle": @"RB：甩尾 · Select：跳躍 / 搖動 · A：加速 · LT：道具 · LB：後視",
        @"standardTitle": @"標準 Wii 控制器",
        @"standardSubtitle": @"預設配置（RB：搖動 · B：煞車 / 返回 · Select：-）",
        @"connectController": @"請先連接 Xbox 或 MFi 控制器",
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

NS_ASSUME_NONNULL_END
#endif
