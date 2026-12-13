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
    // Switch Pro, Backbone, etc.), working identically in Nunchuk or Classic mode:
    //   RB / R1 (R Shoulder) -> Buttons/B & Classic R (Drift / Hop)
    //   Select / Share (Options) -> Shake X/Y/Z & Classic D-Pad Up (Trick jump / Wheelie / Shake)
    //   A / Cross -> Accelerate, LT / L2 -> Item, LB / L1 -> Look behind, L Stick -> Steer, Start -> Pause (+)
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
    return ProfileId::MarioKartWii;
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
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1: drift · Select: hop / shake · A: accelerate · LT / L2: item · LB / L1: rear view",
        @"preloadedPrefix": @"Preloaded for this game",
        @"standardTitle": @"Standard Wii controller",
        @"standardSubtitle": @"Default gamepad layout (RB / R1: shake · B: brake / back · Select: -)",
        @"connectController": @"Connect a controller first",
        @"custom": @"Custom",
      },
      @"fr": @{
        @"row": @"Profil de commandes",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1 : déraper · Select : sauter / secouer · A : accélérer · LT / L2 : objet · LB / L1 : arrière",
        @"preloadedPrefix": @"Préchargé pour ce jeu",
        @"standardTitle": @"Manette Wii standard",
        @"standardSubtitle": @"Réglage par défaut (RB / R1 : secouer · B : freiner / retour · Select : -)",
        @"connectController": @"Connectez d’abord une manette",
        @"custom": @"Personnalisé",
      },
      @"de": @{
        @"row": @"Steuerungsprofil",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1: Driften · Select: Springen / Schütteln · A: Gas · LT / L2: Item · LB / L1: Rückblick",
        @"preloadedPrefix": @"Für dieses Spiel vorgeladen",
        @"standardTitle": @"Standard-Wii-Controller",
        @"standardSubtitle": @"Standardbelegung (RB / R1: Schütteln · B: Bremsen / Zurück · Select: -)",
        @"connectController": @"Zuerst einen Controller verbinden",
        @"custom": @"Benutzerdefiniert",
      },
      @"es": @{
        @"row": @"Perfil de controles",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1: derrapar · Select: saltar / agitar · A: acelerar · LT / L2: objeto · LB / L1: mirar atrás",
        @"preloadedPrefix": @"Precargado para este juego",
        @"standardTitle": @"Mando Wii estándar",
        @"standardSubtitle": @"Diseño predeterminado (RB / R1: agitar · B: frenar / atrás · Select: -)",
        @"connectController": @"Conecta primero un mando",
        @"custom": @"Personalizado",
      },
      @"it": @{
        @"row": @"Profilo comandi",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1: derapata · Select: salta / scuoti · A: accelera · LT / L2: oggetto · LB / L1: guarda dietro",
        @"preloadedPrefix": @"Precaricato per questo gioco",
        @"standardTitle": @"Controller Wii standard",
        @"standardSubtitle": @"Layout predefinito (RB / R1: scuoti · B: frena / indietro · Select: -)",
        @"connectController": @"Collega prima un controller",
        @"custom": @"Personalizzato",
      },
      @"pt": @{
        @"row": @"Perfil de controles",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1: derrapar · Select: saltar / sacudir · A: acelerar · LT / L2: item · LB / L1: olhar atrás",
        @"preloadedPrefix": @"Pré-carregado para este jogo",
        @"standardTitle": @"Controle Wii padrão",
        @"standardSubtitle": @"Padrão do controle (RB / R1: sacudir · B: frear / voltar · Select: -)",
        @"connectController": @"Conecte primeiro um controle",
        @"custom": @"Personalizado",
      },
      @"ru": @{
        @"row": @"Профиль управления",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1: дрифт · Select: прыжок / встряхнуть · A: газ · LT / L2: предмет · LB / L1: назад",
        @"preloadedPrefix": @"Предзагружено для этой игры",
        @"standardTitle": @"Стандартный контроллер Wii",
        @"standardSubtitle": @"По умолчанию (RB / R1: встряхивание · B: тормоз / назад · Select: -)",
        @"connectController": @"Сначала подключите контроллер",
        @"custom": @"Пользовательский",
      },
      @"id": @{
        @"row": @"Profil kontrol",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1: drift · Select: lompat / goyangkan · A: gas · LT / L2: item · LB / L1: lihat belakang",
        @"preloadedPrefix": @"Dimuat otomatis untuk game ini",
        @"standardTitle": @"Kontroler Wii standar",
        @"standardSubtitle": @"Tata letak bawaan (RB / R1: goyangkan · B: rem / kembali · Select: -)",
        @"connectController": @"Hubungkan kontroler terlebih dahulu",
        @"custom": @"Kustom",
      },
      @"ja": @{
        @"row": @"コントローラプロファイル",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1: ドリフト · Select: ジャンプ / 振る · A: アクセル · LT / L2: アイテム · LB / L1: 後方確認",
        @"preloadedPrefix": @"このゲーム用に事前読み込み済み",
        @"standardTitle": @"標準 Wii コントローラ",
        @"standardSubtitle": @"標準設定（RB / R1: 振る · B: ブレーキ / 戻る · Select: -）",
        @"connectController": @"先にコントローラを接続してください",
        @"custom": @"カスタム",
      },
      @"ko": @{
        @"row": @"컨트롤러 프로필",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1: 드리프트 · Select: 점프 / 흔들기 · A: 가속 · LT / L2: 아이템 · LB / L1: 뒤 보기",
        @"preloadedPrefix": @"이 게임에 미리 로드됨",
        @"standardTitle": @"표준 Wii 컨트롤러",
        @"standardSubtitle": @"기본 배치 (RB / R1: 흔들기 · B: 브레이크 / 뒤로 · Select: -)",
        @"connectController": @"먼저 컨트롤러를 연결하세요",
        @"custom": @"사용자 지정",
      },
      @"zh": @{
        @"row": @"手柄配置文件",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1：漂移 · Select：跳跃 / 摇动 · A：加速 · LT / L2：道具 · LB / L1：后视",
        @"preloadedPrefix": @"已为此游戏预加载",
        @"standardTitle": @"标准 Wii 手柄",
        @"standardSubtitle": @"默认按键（RB / R1：摇动 · B：刹车 / 返回 · Select：-）",
        @"connectController": @"请先连接手柄",
        @"custom": @"自定义",
      },
      @"zh_Hant": @{
        @"row": @"控制器設定檔",
        @"mkwiiTitle": @"Mario Kart Wii",
        @"mkwiiSubtitle": @"RB / R1：甩尾 · Select：跳躍 / 搖動 · A：加速 · LT / L2：道具 · LB / L1：後視",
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

NS_ASSUME_NONNULL_END
#endif
