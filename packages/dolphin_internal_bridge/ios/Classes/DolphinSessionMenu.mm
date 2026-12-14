#import <GameController/GameController.h>
#import <neo_cheat_catalog/NeoUnifiedCheatList.h>
#import "DolphinSessionMenu.h"
#import <rewind_translation/RewindTranslation.h>
#import "DOLOrientation.h"
#import "DolphinRetroAchievementsAccount.h"
#include "DOLManualCheatEditor.h"
#include "NeoUnifiedNativeImport.h"
#import <neo_cheat_catalog/NeoUnifiedCheatBrowser.h>
#import "DolphinFramePacing.h"
#include "DolphinPhoneShakeLabels.h"
#include "TouchController/TCManagerInterface.h"
#include "TouchController/DolphinShakeAssignment.h"
#include "TouchController/DolphinControllerProfiles.h"
#include "DOLTextureLabels.h"
#include "DOLShaderLabels.h"
#include "DolphinPhoneShakePreferences.h"
#import "DOLNetPlayIcon.h"
#include "DOLMetalFXCapabilities.h"

typedef NS_ENUM(NSInteger, DOLMenuPage) {
  DOLMenuRoot, DOLMenuGraphics, DOLMenuHacks, DOLMenuCheats, DOLMenuControls = 5, DOLMenuChoices, DOLMenuDevices, DOLMenuInputs, DOLMenuConsole, DOLMenuSaveStates, DOLMenuLoadStates, DOLMenuRecording,
  DOLMenuTouchControls, DOLMenuNetPlay
};

static void DOLMenuOnMain(dispatch_block_t block) {
  if (NSThread.isMainThread) block();
  else dispatch_async(dispatch_get_main_queue(), block);
}

static NSString* DOLVisualMapperText(NSString* key, NSString* _Nullable locale) {
  static NSDictionary<NSString*, NSDictionary<NSString*, NSString*>*>* table;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    table = @{
      @"en": @{
        @"cardTitle": @"Visual controller mapper (GC / Wii)",
        @"cardSubtitle": @"Tap any button on the controller to remap · Classic list remains below",
        @"navGC": @"GameCube Controller",
        @"navWii": @"Wii Remote & Nunchuk",
        @"navClassic": @"Wii Classic Controller",
        @"legacyList": @"Classic list",
        @"segGC": @"GameCube",
        @"segWii": @"Wii Remote",
        @"extPrefix": @"Extension",
        @"playerPrefix": @"P",
        @"tapHint": @"Tap a button on the controller to change its binding",
        @"connected": @"Controller",
        @"touchOnly": @"Touchscreen (connect a gamepad or use the list)",
        @"current": @"Current",
        @"unassigned": @"Unassigned",
        @"pressPrompt": @"Press any button, trigger or stick on your controller now…",
        @"noGamepadPrompt": @"No physical controller detected. Connect a gamepad or pick an input from the fallback list.",
        @"fallbackList": @"Choose from list (fallback)",
        @"clear": @"Clear binding",
        @"cancel": @"Cancel",
        @"chooseDirection": @"Choose a direction to remap",
        @"up": @"Up", @"down": @"Down", @"left": @"Left", @"right": @"Right",
        @"shake": @"Shake",
        @"mainStick": @"Control Stick", @"cStick": @"C-Stick", @"stick": @"Stick",
        @"leftStick": @"Left Stick", @"rightStick": @"Right Stick", @"dpad": @"D-Pad",
      },
      @"fr": @{
        @"cardTitle": @"Manette visuelle (GC / Wii)",
        @"cardSubtitle": @"Touchez un bouton sur la manette pour changer la touche · Liste de secours ci-dessous",
        @"navGC": @"Manette GameCube",
        @"navWii": @"Wiimote & Nunchuk",
        @"navClassic": @"Manette Classique Wii",
        @"legacyList": @"Liste classique",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Extension",
        @"playerPrefix": @"J",
        @"tapHint": @"Touchez un bouton sur la manette pour modifier sa touche",
        @"connected": @"Manette",
        @"touchOnly": @"Tactile (connectez une manette ou choisissez dans la liste)",
        @"current": @"Actuel",
        @"unassigned": @"Aucune",
        @"pressPrompt": @"Appuyez maintenant sur une touche, gâchette ou direction de votre manette…",
        @"noGamepadPrompt": @"Aucune manette physique détectée. Connectez une manette ou utilisez la liste de secours.",
        @"fallbackList": @"Choisir dans la liste (secours)",
        @"clear": @"Effacer la touche",
        @"cancel": @"Annuler",
        @"chooseDirection": @"Choisissez une direction à configurer",
        @"up": @"Haut", @"down": @"Bas", @"left": @"Gauche", @"right": @"Droite",
        @"shake": @"Secouer",
        @"mainStick": @"Stick", @"cStick": @"Stick C", @"stick": @"Stick",
        @"leftStick": @"Stick G", @"rightStick": @"Stick D", @"dpad": @"Croix",
      },
      @"de": @{
        @"cardTitle": @"Visueller Controller-Mapper (GC / Wii)",
        @"cardSubtitle": @"Tippe auf eine Taste am Controller · Klassische Liste bleibt unten",
        @"navGC": @"GameCube-Controller",
        @"navWii": @"Wii-Fernbedienung & Nunchuk",
        @"navClassic": @"Wii Classic Controller",
        @"legacyList": @"Klassische Liste",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Erweiterung",
        @"playerPrefix": @"S",
        @"tapHint": @"Tippe auf eine Taste am Controller, um sie neu zu belegen",
        @"connected": @"Controller",
        @"touchOnly": @"Touchscreen (Controller verbinden oder Liste verwenden)",
        @"current": @"Aktuell",
        @"unassigned": @"Nicht belegt",
        @"pressPrompt": @"Drücke jetzt eine Taste, Schultertaste oder Richtung auf deinem Controller…",
        @"noGamepadPrompt": @"Kein physischer Controller erkannt. Verbinde einen Controller oder wähle aus der Liste.",
        @"fallbackList": @"Aus Liste wählen (Ersatz)",
        @"clear": @"Belegung löschen",
        @"cancel": @"Abbrechen",
        @"chooseDirection": @"Richtung zum Belegen wählen",
        @"up": @"Hoch", @"down": @"Runter", @"left": @"Links", @"right": @"Rechts",
        @"shake": @"Schütteln",
        @"mainStick": @"Stick", @"cStick": @"C-Stick", @"stick": @"Stick",
        @"leftStick": @"Linker Stick", @"rightStick": @"Rechter Stick", @"dpad": @"Steuerkreuz",
      },
      @"es": @{
        @"cardTitle": @"Mando visual (GC / Wii)",
        @"cardSubtitle": @"Toca un botón del mando para reasignar · Lista clásica disponible abajo",
        @"navGC": @"Mando GameCube",
        @"navWii": @"Mando de Wii y Nunchuk",
        @"navClassic": @"Mando Clásico de Wii",
        @"legacyList": @"Lista clásica",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Extensión",
        @"playerPrefix": @"J",
        @"tapHint": @"Toca cualquier botón del mando para cambiar su asignación",
        @"connected": @"Mando",
        @"touchOnly": @"Táctil (conecta un mando o usa la lista)",
        @"current": @"Actual",
        @"unassigned": @"Sin asignar",
        @"pressPrompt": @"Pulsa ahora un botón, gatillo o dirección en tu mando…",
        @"noGamepadPrompt": @"No se detectó ningún mando físico. Conecta uno o elige en la lista de respaldo.",
        @"fallbackList": @"Elegir en la lista (respaldo)",
        @"clear": @"Borrar asignación",
        @"cancel": @"Cancelar",
        @"chooseDirection": @"Elige una dirección para asignar",
        @"up": @"Arriba", @"down": @"Abajo", @"left": @"Izquierda", @"right": @"Derecha",
        @"shake": @"Agitar",
        @"mainStick": @"Stick", @"cStick": @"Stick C", @"stick": @"Stick",
        @"leftStick": @"Stick izq.", @"rightStick": @"Stick der.", @"dpad": @"Cruceta",
      },
      @"it": @{
        @"cardTitle": @"Controller visivo (GC / Wii)",
        @"cardSubtitle": @"Tocca un tasto sul controller per riassegnarlo · Lista classica sotto",
        @"navGC": @"Controller GameCube",
        @"navWii": @"Telecomando Wii e Nunchuk",
        @"navClassic": @"Controller Classico Wii",
        @"legacyList": @"Lista classica",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Estensione",
        @"playerPrefix": @"G",
        @"tapHint": @"Tocca un pulsante sul controller per cambiarne il comando",
        @"connected": @"Controller",
        @"touchOnly": @"Touch (collega un controller o usa la lista)",
        @"current": @"Attuale",
        @"unassigned": @"Non assegnato",
        @"pressPrompt": @"Premi ora un pulsante, grilletto o direzione sul controller…",
        @"noGamepadPrompt": @"Nessun controller fisico rilevato. Collegalo o scegli dalla lista di riserva.",
        @"fallbackList": @"Scegli dalla lista (riserva)",
        @"clear": @"Rimuovi tasto",
        @"cancel": @"Annulla",
        @"chooseDirection": @"Scegli una direzione da configurare",
        @"up": @"Su", @"down": @"Giù", @"left": @"Sinistra", @"right": @"Destra",
        @"shake": @"Scuoti",
        @"mainStick": @"Stick", @"cStick": @"Stick C", @"stick": @"Stick",
        @"leftStick": @"Stick sx", @"rightStick": @"Stick dx", @"dpad": @"Croce",
      },
      @"pt": @{
        @"cardTitle": @"Controle visual (GC / Wii)",
        @"cardSubtitle": @"Toque em um botão do controle para remapeá-lo · Lista clássica abaixo",
        @"navGC": @"Controle GameCube",
        @"navWii": @"Wii Remote e Nunchuk",
        @"navClassic": @"Controle Clássico Wii",
        @"legacyList": @"Lista clássica",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Extensão",
        @"playerPrefix": @"J",
        @"tapHint": @"Toque em qualquer botão do controle para mudar a tecla",
        @"connected": @"Controle",
        @"touchOnly": @"Toque (conecte um controle ou use a lista)",
        @"current": @"Atual",
        @"unassigned": @"Não definido",
        @"pressPrompt": @"Pressione agora um botão, gatilho ou direção no seu controle…",
        @"noGamepadPrompt": @"Nenhum controle físico detectado. Conecte um controle ou escolha na lista.",
        @"fallbackList": @"Escolher na lista (alternativa)",
        @"clear": @"Limpar tecla",
        @"cancel": @"Cancelar",
        @"chooseDirection": @"Escolha uma direção para mapear",
        @"up": @"Cima", @"down": @"Baixo", @"left": @"Esquerda", @"right": @"Direita",
        @"shake": @"Sacudir",
        @"mainStick": @"Stick", @"cStick": @"Stick C", @"stick": @"Stick",
        @"leftStick": @"Stick Esq.", @"rightStick": @"Stick Dir.", @"dpad": @"Direcional",
      },
      @"ru": @{
        @"cardTitle": @"Визуальный контроллер (GC / Wii)",
        @"cardSubtitle": @"Нажмите кнопку на геймпаде для настройки · Обычный список ниже",
        @"navGC": @"Контроллер GameCube",
        @"navWii": @"Wii Remote и Nunchuk",
        @"navClassic": @"Wii Classic Controller",
        @"legacyList": @"Обычный список",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Модуль",
        @"playerPrefix": @"И",
        @"tapHint": @"Нажмите на кнопку на схеме контроллера для переназначения",
        @"connected": @"Геймпад",
        @"touchOnly": @"Сенсор (подключите геймпад или используйте список)",
        @"current": @"Текущая",
        @"unassigned": @"Не назначено",
        @"pressPrompt": @"Нажмите сейчас кнопку, триггер или стик на геймпаде…",
        @"noGamepadPrompt": @"Физический контроллер не обнаружен. Подключите его или выберите из списка.",
        @"fallbackList": @"Выбрать из списка (резерв)",
        @"clear": @"Очистить",
        @"cancel": @"Отмена",
        @"chooseDirection": @"Выберите направление",
        @"up": @"Вверх", @"down": @"Вниз", @"left": @"Влево", @"right": @"Вправо",
        @"shake": @"Встряхнуть",
        @"mainStick": @"Стик", @"cStick": @"C-стик", @"stick": @"Стик",
        @"leftStick": @"Левый стик", @"rightStick": @"Правый стик", @"dpad": @"Крестовина",
      },
      @"id": @{
        @"cardTitle": @"Pemeta kontroler visual (GC / Wii)",
        @"cardSubtitle": @"Ketuk tombol di kontroler untuk mengubah · Daftar klasik tetap di bawah",
        @"navGC": @"Kontroler GameCube",
        @"navWii": @"Wii Remote & Nunchuk",
        @"navClassic": @"Wii Classic Controller",
        @"legacyList": @"Daftar klasik",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Ekstensi",
        @"playerPrefix": @"P",
        @"tapHint": @"Ketuk tombol pada gambar kontroler untuk mengubah tombol",
        @"connected": @"Kontroler",
        @"touchOnly": @"Sentuh (hubungkan kontroler atau gunakan daftar)",
        @"current": @"Saat ini",
        @"unassigned": @"Kosong",
        @"pressPrompt": @"Tekan tombol, pemicu, atau stik pada kontroler Anda sekarang…",
        @"noGamepadPrompt": @"Kontroler fisik tidak terdeteksi. Hubungkan kontroler atau pilih dari daftar.",
        @"fallbackList": @"Pilih dari daftar (cadangan)",
        @"clear": @"Hapus",
        @"cancel": @"Batal",
        @"chooseDirection": @"Pilih arah yang ingin diatur",
        @"up": @"Atas", @"down": @"Bawah", @"left": @"Kiri", @"right": @"Kanan",
        @"shake": @"Goyangkan",
        @"mainStick": @"Stik", @"cStick": @"C-Stick", @"stick": @"Stik",
        @"leftStick": @"Stik Kiri", @"rightStick": @"Stik Kanan", @"dpad": @"D-Pad",
      },
      @"ja": @{
        @"cardTitle": @"ビジュアルコントローラ設定 (GC / Wii)",
        @"cardSubtitle": @"コントローラ上のボタンをタップして変更 · 従来のリストも下に残ります",
        @"navGC": @"ゲームキューブ コントローラ",
        @"navWii": @"Wiiリモコン & ヌンチャク",
        @"navClassic": @"クラシックコントローラ",
        @"legacyList": @"従来リスト",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"拡張",
        @"playerPrefix": @"P",
        @"tapHint": @"コントローラ上のボタンをタップして割り当てを変更",
        @"connected": @"コントローラ",
        @"touchOnly": @"タッチ操作（コントローラ接続またはリスト選択）",
        @"current": @"現在",
        @"unassigned": @"未設定",
        @"pressPrompt": @"コントローラのボタン・トリガー・スティックを押してください…",
        @"noGamepadPrompt": @"物理コントローラが見つかりません。接続するかリストから選択してください。",
        @"fallbackList": @"リストから選ぶ（予備）",
        @"clear": @"割り当て解除",
        @"cancel": @"キャンセル",
        @"chooseDirection": @"設定する方向を選択",
        @"up": @"上", @"down": @"下", @"left": @"左", @"right": @"右",
        @"shake": @"振る",
        @"mainStick": @"スティック", @"cStick": @"Cスティック", @"stick": @"スティック",
        @"leftStick": @"左スティック", @"rightStick": @"右スティック", @"dpad": @"十字ボタン",
      },
      @"ko": @{
        @"cardTitle": @"비주얼 컨트롤러 설정 (GC / Wii)",
        @"cardSubtitle": @"컨트롤러의 버튼을 탭하여 키 변경 · 기존 목록은 아래에 유지됩니다",
        @"navGC": @"게임큐브 컨트롤러",
        @"navWii": @"Wii 리모컨 & 눈차크",
        @"navClassic": @"Wii 클래식 컨트롤러",
        @"legacyList": @"기존 목록",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"확장",
        @"playerPrefix": @"P",
        @"tapHint": @"컨트롤러 그림에서 버튼을 탭해 키를 변경하세요",
        @"connected": @"컨트롤러",
        @"touchOnly": @"터치 (컨트롤러를 연결하거나 목록에서 선택)",
        @"current": @"현재",
        @"unassigned": @"미지정",
        @"pressPrompt": @"지금 컨트롤러의 버튼, 트리거 또는 스틱을 누르세요…",
        @"noGamepadPrompt": @"물리 컨트롤러가 감지되지 않았습니다. 연결하거나 목록에서 선택하세요.",
        @"fallbackList": @"목록에서 선택 (대체)",
        @"clear": @"지우기",
        @"cancel": @"취소",
        @"chooseDirection": @"변경할 방향 선택",
        @"up": @"위", @"down": @"아래", @"left": @"왼쪽", @"right": @"오른쪽",
        @"shake": @"흔들기",
        @"mainStick": @"스틱", @"cStick": @"C-스틱", @"stick": @"스틱",
        @"leftStick": @"왼쪽 스틱", @"rightStick": @"오른쪽 스틱", @"dpad": @"방향키",
      },
      @"zh": @{
        @"cardTitle": @"可视化手柄映射 (GC / Wii)",
        @"cardSubtitle": @"点击手柄上的按键即可改键 · 下方保留传统列表",
        @"navGC": @"GameCube 手柄",
        @"navWii": @"Wii 遥控器与双节棍",
        @"navClassic": @"Wii 经典手柄",
        @"legacyList": @"传统列表",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"扩展",
        @"playerPrefix": @"P",
        @"tapHint": @"点击手柄图上的任意按键修改映射",
        @"connected": @"手柄",
        @"touchOnly": @"触屏（连接手柄或从列表选择）",
        @"current": @"当前",
        @"unassigned": @"未设置",
        @"pressPrompt": @"请立即按下手柄上的按键、扳机或方向…",
        @"noGamepadPrompt": @"未检测到物理手柄。请先连接手柄，或从备用列表选择。",
        @"fallbackList": @"从列表选择（备用）",
        @"clear": @"清除映射",
        @"cancel": @"取消",
        @"chooseDirection": @"选择要设置的方向",
        @"up": @"上", @"down": @"下", @"left": @"左", @"right": @"右",
        @"shake": @"摇动",
        @"mainStick": @"摇杆", @"cStick": @"C 摇杆", @"stick": @"摇杆",
        @"leftStick": @"左摇杆", @"rightStick": @"右摇杆", @"dpad": @"十字键",
      },
      @"zh_Hant": @{
        @"cardTitle": @"視覺化手把對應 (GC / Wii)",
        @"cardSubtitle": @"點擊手把上的按鍵即可改鍵 · 下方保留傳統列表",
        @"navGC": @"GameCube 控制器",
        @"navWii": @"Wii 遙控器與雙節棍",
        @"navClassic": @"Wii 經典控制器",
        @"legacyList": @"傳統列表",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"擴充",
        @"playerPrefix": @"P",
        @"tapHint": @"點擊手把圖上的任意按鍵修改對應",
        @"connected": @"控制器",
        @"touchOnly": @"觸控（連接手把或從列表選擇）",
        @"current": @"目前",
        @"unassigned": @"未設定",
        @"pressPrompt": @"請立即按下手把上的按鍵、扳機或方向…",
        @"noGamepadPrompt": @"未偵測到實體手把。請先連接手把，或從備用列表選擇。",
        @"fallbackList": @"從列表選擇（備用）",
        @"clear": @"清除對應",
        @"cancel": @"取消",
        @"chooseDirection": @"選擇要設定的方向",
        @"up": @"上", @"down": @"下", @"left": @"左", @"right": @"右",
        @"shake": @"搖動",
        @"mainStick": @"搖桿", @"cStick": @"C 搖桿", @"stick": @"搖桿",
        @"leftStick": @"左搖桿", @"rightStick": @"右搖桿", @"dpad": @"十字鍵",
      },
    };
  });
  NSString* lang = locale.length ? locale : @"en";
  NSDictionary* dict = table[lang] ?: table[[lang componentsSeparatedByString:@"_"].firstObject ?: @"en"] ?: table[@"en"];
  return dict[key] ?: table[@"en"][key] ?: key;
}

static NSString* DOLFriendlySingleToken(NSString* raw) {
  NSString* s = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  while ([s hasPrefix:@"("] && [s hasSuffix:@")"] && s.length > 2) {
    s = [[s substringWithRange:NSMakeRange(1, s.length - 2)]
         stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  }
  NSRange gt = [s rangeOfString:@">"];
  if (gt.location != NSNotFound) {
    s = [[s substringToIndex:gt.location]
         stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  }
  s = [s stringByReplacingOccurrencesOfString:@"`" withString:@""];
  s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if ([s hasPrefix:@"iOS/"]) return @"";
  NSRange colon = [s rangeOfString:@":" options:NSBackwardsSearch];
  if (colon.location != NSNotFound && colon.location + 1 < s.length) {
    s = [s substringFromIndex:colon.location + 1];
  }
  static NSDictionary<NSString*, NSString*>* shortNames;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    shortNames = @{
      @"Button A": @"A", @"Button B": @"B", @"Button X": @"X", @"Button Y": @"Y",
      @"R Shoulder": @"RB", @"L Shoulder": @"LB",
      @"R Trigger": @"RT", @"L Trigger": @"LT",
      @"Options": @"Sel", @"Menu": @"Start", @"Home": @"Home",
      @"L Stick": @"L3", @"R Stick": @"R3",
      @"L Stick Y+": @"L↑", @"L Stick Y-": @"L↓", @"L Stick X-": @"L←", @"L Stick X+": @"L→",
      @"R Stick Y+": @"R↑", @"R Stick Y-": @"R↓", @"R Stick X-": @"R←", @"R Stick X+": @"R→",
      @"D-Pad Up": @"↑", @"D-Pad Down": @"↓", @"D-Pad Left": @"←", @"D-Pad Right": @"→",
      @"Touchpad": @"Pad",
    };
  });
  return shortNames[s] ?: s;
}

static NSString* DOLFriendlyBindingBadge(NSString* _Nullable expression) {
  if (![expression isKindOfClass:NSString.class] || !expression.length) return @"—";
  NSMutableArray<NSString*>* parts = [NSMutableArray array];
  for (NSString* piece in [expression componentsSeparatedByString:@"|"]) {
    NSString* friendly = DOLFriendlySingleToken(piece);
    if (friendly.length && ![parts containsObject:friendly]) [parts addObject:friendly];
  }
  if (!parts.count) return @"Touch";
  if (parts.count > 2) return [NSString stringWithFormat:@"%@/%@", parts[0], parts[1]];
  return [parts componentsJoinedByString:@"/"];
}

typedef NS_ENUM(NSInteger, DOLVisualControllerStyle) {
  DOLVisualControllerStyleGameCube = 0,
  DOLVisualControllerStyleWiiNunchuk = 1,
  DOLVisualControllerStyleWiiClassic = 2,
};

@interface DOLVisualHotspotSpec : NSObject
@property(nonatomic, copy) NSString* title;
@property(nonatomic, copy) NSString* badge;
@property(nonatomic, copy) NSString* identifier;
@property(nonatomic, copy) NSArray<NSString*>* controlIds; // 1 for single button, 4 for Up/Down/Left/Right
@property(nonatomic, assign) CGRect normalizedRect;
@property(nonatomic, strong) UIColor* fillColor;
@property(nonatomic, strong) UIColor* accentColor;
@property(nonatomic, assign) BOOL circular;
@end

@implementation DOLVisualHotspotSpec
@end

@interface DOLControllerCanvasView : UIView
@property(nonatomic, assign) DOLVisualControllerStyle style;
@property(nonatomic, copy) NSArray<DOLVisualHotspotSpec*>* hotspots;
@property(nonatomic, copy) void (^onTapHotspot)(DOLVisualHotspotSpec* spec);
@end

@implementation DOLControllerCanvasView {
  NSMutableArray<UIButton*>* _buttons;
}

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    _buttons = [NSMutableArray array];
  }
  return self;
}

- (CGRect)canvasDrawRect {
  const CGFloat pad = 10.0;
  CGRect inset = CGRectInset(self.bounds, pad, pad);
  if (inset.size.width <= 1 || inset.size.height <= 1) return self.bounds;
  const CGFloat targetAspect =
      self.style == DOLVisualControllerStyleWiiClassic ? 1.85 :
      (self.style == DOLVisualControllerStyleWiiNunchuk ? 1.72 : 1.50);
  CGFloat w = inset.size.width;
  CGFloat h = w / targetAspect;
  if (h > inset.size.height) {
    h = inset.size.height;
    w = h * targetAspect;
  }
  return CGRectMake(CGRectGetMidX(inset) - w * 0.5, CGRectGetMidY(inset) - h * 0.5, w, h);
}

- (void)setStyle:(DOLVisualControllerStyle)style {
  _style = style;
  [self setNeedsDisplay];
  [self setNeedsLayout];
}

- (void)setHotspots:(NSArray<DOLVisualHotspotSpec*>*)hotspots {
  _hotspots = [hotspots copy];
  for (UIButton* btn in _buttons) [btn removeFromSuperview];
  [_buttons removeAllObjects];

  for (NSUInteger idx = 0; idx < _hotspots.count; ++idx) {
    DOLVisualHotspotSpec* spec = _hotspots[idx];
    UIButton* btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.tag = (NSInteger)idx;
    btn.accessibilityIdentifier = spec.identifier;
    btn.accessibilityLabel = [NSString stringWithFormat:@"%@ — %@", spec.title, spec.badge];
    btn.backgroundColor = [spec.fillColor colorWithAlphaComponent:0.92];
    btn.layer.borderWidth = 1.5;
    btn.layer.borderColor = [spec.accentColor colorWithAlphaComponent:0.95].CGColor;
    btn.layer.shadowColor = UIColor.blackColor.CGColor;
    btn.layer.shadowOpacity = 0.35;
    btn.layer.shadowRadius = 3.0;
    btn.layer.shadowOffset = CGSizeMake(0, 1.5);
    btn.clipsToBounds = NO;
    btn.titleLabel.numberOfLines = 2;
    btn.titleLabel.textAlignment = NSTextAlignmentCenter;
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.65;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    btn.contentEdgeInsets = UIEdgeInsetsMake(2, 4, 2, 4);
#pragma clang diagnostic pop

    NSMutableAttributedString* attr = [[NSMutableAttributedString alloc] init];
    [attr appendAttributedString:[[NSAttributedString alloc] initWithString:spec.title attributes:@{
      NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightBold],
      NSForegroundColorAttributeName: UIColor.whiteColor,
    }]];
    if (spec.badge.length) {
      [attr appendAttributedString:[[NSAttributedString alloc] initWithString:[@"\n" stringByAppendingString:spec.badge] attributes:@{
        NSFontAttributeName: [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: [spec.badge isEqual:@"—"]
            ? [UIColor colorWithWhite:0.78 alpha:0.9]
            : [UIColor colorWithRed:0.65 green:0.95 blue:1.0 alpha:1.0],
      }]];
    }
    [btn setAttributedTitle:attr forState:UIControlStateNormal];
    [btn addTarget:self action:@selector(hotspotPressed:) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:btn];
    [_buttons addObject:btn];
  }
  [self setNeedsLayout];
  [self setNeedsDisplay];
}

- (void)hotspotPressed:(UIButton*)sender {
  const NSInteger idx = sender.tag;
  if (idx < 0 || idx >= (NSInteger)_hotspots.count) return;
  [UIView animateWithDuration:0.08 animations:^{
    sender.transform = CGAffineTransformMakeScale(0.92, 0.92);
  } completion:^(__unused BOOL finished) {
    [UIView animateWithDuration:0.12 animations:^{
      sender.transform = CGAffineTransformIdentity;
    }];
  }];
  if (self.onTapHotspot) self.onTapHotspot(_hotspots[(NSUInteger)idx]);
}

- (void)layoutSubviews {
  [super layoutSubviews];
  CGRect box = [self canvasDrawRect];
  for (NSUInteger idx = 0; idx < _buttons.count && idx < _hotspots.count; ++idx) {
    DOLVisualHotspotSpec* spec = _hotspots[idx];
    UIButton* btn = _buttons[idx];
    CGRect n = spec.normalizedRect;
    CGFloat w = MAX(38.0, n.size.width * box.size.width);
    CGFloat h = MAX(32.0, n.size.height * box.size.height);
    if (spec.circular) {
      CGFloat side = MAX(38.0, MIN(w, h));
      w = side;
      h = side;
    }
    CGFloat cx = box.origin.x + CGRectGetMidX(n) * box.size.width;
    CGFloat cy = box.origin.y + CGRectGetMidY(n) * box.size.height;
    btn.frame = CGRectIntegral(CGRectMake(cx - w * 0.5, cy - h * 0.5, w, h));
    btn.layer.cornerRadius = spec.circular ? (btn.bounds.size.height * 0.5) : MIN(12.0, btn.bounds.size.height * 0.36);
  }
}

- (void)drawRect:(CGRect)rect {
  CGContextRef ctx = UIGraphicsGetCurrentContext();
  if (!ctx) return;
  CGRect b = [self canvasDrawRect];
  if (b.size.width < 20 || b.size.height < 20) return;
  auto pt = ^(CGFloat nx, CGFloat ny) {
    return CGPointMake(b.origin.x + nx * b.size.width, b.origin.y + ny * b.size.height);
  };
  auto rc = ^(CGFloat nx, CGFloat ny, CGFloat nw, CGFloat nh) {
    return CGRectMake(b.origin.x + nx * b.size.width, b.origin.y + ny * b.size.height,
                      nw * b.size.width, nh * b.size.height);
  };

  CGContextSaveGState(ctx);
  if (self.style == DOLVisualControllerStyleGameCube) {
    // Authentic GameCube indigo shell with sculpted grips and twin circular domes.
    UIBezierPath* shell = [UIBezierPath bezierPath];
    [shell moveToPoint:pt(0.20, 0.14)];
    [shell addQuadCurveToPoint:pt(0.50, 0.12) controlPoint:pt(0.35, 0.08)];
    [shell addQuadCurveToPoint:pt(0.80, 0.14) controlPoint:pt(0.65, 0.08)];
    [shell addCurveToPoint:pt(0.95, 0.42) controlPoint1:pt(0.92, 0.16) controlPoint2:pt(0.97, 0.28)];
    [shell addCurveToPoint:pt(0.87, 0.92) controlPoint1:pt(0.95, 0.68) controlPoint2:pt(0.94, 0.88)];
    [shell addCurveToPoint:pt(0.73, 0.88) controlPoint1:pt(0.81, 0.96) controlPoint2:pt(0.75, 0.94)];
    [shell addCurveToPoint:pt(0.67, 0.72) controlPoint1:pt(0.71, 0.82) controlPoint2:pt(0.70, 0.76)];
    [shell addQuadCurveToPoint:pt(0.50, 0.74) controlPoint:pt(0.59, 0.78)];
    [shell addQuadCurveToPoint:pt(0.33, 0.72) controlPoint:pt(0.41, 0.78)];
    [shell addCurveToPoint:pt(0.27, 0.88) controlPoint1:pt(0.30, 0.76) controlPoint2:pt(0.29, 0.82)];
    [shell addCurveToPoint:pt(0.13, 0.92) controlPoint1:pt(0.25, 0.94) controlPoint2:pt(0.19, 0.96)];
    [shell addCurveToPoint:pt(0.05, 0.42) controlPoint1:pt(0.06, 0.88) controlPoint2:pt(0.05, 0.68)];
    [shell addCurveToPoint:pt(0.20, 0.14) controlPoint1:pt(0.03, 0.28) controlPoint2:pt(0.08, 0.16)];
    [shell closePath];

    [[UIColor colorWithRed:0.25 green:0.22 blue:0.54 alpha:0.96] setFill];
    [shell fill];
    [[UIColor colorWithRed:0.56 green:0.54 blue:0.92 alpha:0.70] setStroke];
    shell.lineWidth = 2.0;
    [shell stroke];

    // Inner recessed stick/button wells.
    [[UIColor colorWithRed:0.18 green:0.16 blue:0.42 alpha:0.90] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:rc(0.12, 0.24, 0.22, 0.30)] fill];
    [[UIBezierPath bezierPathWithOvalInRect:rc(0.64, 0.22, 0.26, 0.36)] fill];
    [[UIBezierPath bezierPathWithOvalInRect:rc(0.24, 0.56, 0.16, 0.22)] fill];
    [[UIBezierPath bezierPathWithOvalInRect:rc(0.58, 0.56, 0.16, 0.22)] fill];
  } else if (self.style == DOLVisualControllerStyleWiiNunchuk) {
    // Subtle cord connecting Nunchuk (left) to Wii Remote (right).
    UIBezierPath* cord = [UIBezierPath bezierPath];
    [cord moveToPoint:pt(0.24, 0.88)];
    [cord addCurveToPoint:pt(0.66, 0.92) controlPoint1:pt(0.28, 0.99) controlPoint2:pt(0.56, 0.99)];
    [[UIColor colorWithWhite:0.78 alpha:0.45] setStroke];
    cord.lineWidth = 3.0;
    [cord stroke];

    // Nunchuk ergonomic pearl-white body (left).
    UIBezierPath* nunchuk = [UIBezierPath bezierPathWithRoundedRect:rc(0.07, 0.16, 0.30, 0.74) cornerRadius:b.size.height * 0.16];
    [[UIColor colorWithRed:0.22 green:0.24 blue:0.30 alpha:0.96] setFill];
    [nunchuk fill];
    [[UIColor colorWithWhite:0.86 alpha:0.55] setStroke];
    nunchuk.lineWidth = 2.0;
    [nunchuk stroke];

    // Wii Remote classic sleek vertical body (center-right).
    UIBezierPath* wiimote = [UIBezierPath bezierPathWithRoundedRect:rc(0.49, 0.06, 0.30, 0.88) cornerRadius:b.size.height * 0.07];
    [[UIColor colorWithRed:0.24 green:0.26 blue:0.32 alpha:0.97] setFill];
    [wiimote fill];
    [[UIColor colorWithWhite:0.90 alpha:0.65] setStroke];
    wiimote.lineWidth = 2.0;
    [wiimote stroke];

    // Dark IR sensor strip at top of Wii Remote.
    [[UIColor colorWithWhite:0.08 alpha:0.95] setFill];
    [[UIBezierPath bezierPathWithRoundedRect:rc(0.57, 0.075, 0.14, 0.035) cornerRadius:4] fill];

    // 4 subtle blue player LEDs at bottom of Wii Remote.
    for (int led = 0; led < 4; ++led) {
      UIColor* ledColor = (led == 0)
          ? [UIColor colorWithRed:0.25 green:0.72 blue:1.0 alpha:0.95]
          : [UIColor colorWithWhite:0.45 alpha:0.50];
      [ledColor setFill];
      [[UIBezierPath bezierPathWithOvalInRect:rc(0.56 + led * 0.048, 0.89, 0.022, 0.032)] fill];
    }
  } else {
    // Wii Classic Controller smooth pill silhouette with recessed twin stick wells.
    UIBezierPath* classic = [UIBezierPath bezierPathWithRoundedRect:rc(0.06, 0.18, 0.88, 0.74) cornerRadius:b.size.height * 0.34];
    [[UIColor colorWithRed:0.23 green:0.25 blue:0.32 alpha:0.97] setFill];
    [classic fill];
    [[UIColor colorWithWhite:0.86 alpha:0.60] setStroke];
    classic.lineWidth = 2.0;
    [classic stroke];

    [[UIColor colorWithRed:0.15 green:0.17 blue:0.22 alpha:0.92] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:rc(0.24, 0.54, 0.18, 0.30)] fill];
    [[UIBezierPath bezierPathWithOvalInRect:rc(0.58, 0.54, 0.18, 0.30)] fill];
  }
  CGContextRestoreGState(ctx);
}

@end

@interface DOLVisualControllerMapperController : UIViewController
@property(nonatomic, assign) BOOL wii;
@property(nonatomic, assign) BOOL shakeSession;
@property(nonatomic, assign) NSInteger slot;
@property(nonatomic, copy) NSString* gameTitle;
@property(nonatomic, copy) NSString* gameId;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* labels;
@property(nonatomic, copy) NSDictionary* snapshot;
@property(nonatomic, copy) void (^readSettings)(BOOL wii, NSInteger slot, void (^completion)(NSDictionary*));
@property(nonatomic, copy) void (^applySettings)(NSDictionary* request, void (^completion)(BOOL));
@property(nonatomic, copy) void (^openLegacyBinding)(NSDictionary* binding, BOOL wii, NSInteger slot, NSDictionary* snapshot);
@property(nonatomic, copy) void (^resumeGame)(void);
@property(nonatomic, copy) void (^onModeChanged)(BOOL wii, NSInteger slot);
@end

@implementation DOLVisualControllerMapperController {
  UISegmentedControl* _typeControl;
  UIButton* _extButton;
  UIButton* _profileButton;
  UIButton* _playerButton;
  UILabel* _statusLabel;
  UILabel* _hintLabel;
  DOLControllerCanvasView* _canvasView;
  BOOL _loading;
  NSTimer* _listenTimer;
  __weak UIAlertController* _listenAlert;
  NSMutableSet<NSString*>* _baselinePressed;
}

- (NSString*)locale {
  return self.labels[@"__locale"] ?: @"en";
}

- (NSString*)vtext:(NSString*)key {
  return DOLVisualMapperText(key, [self locale]);
}

- (NSString*)activeExtensionName {
  id exts = self.snapshot[@"extensions"];
  if ([exts isKindOfClass:NSArray.class]) {
    for (id item in (NSArray*)exts) {
      if ([item isKindOfClass:NSDictionary.class] && [item[@"selected"] boolValue] &&
          [item[@"name"] isKindOfClass:NSString.class]) {
        return item[@"name"];
      }
    }
  }
  return @"Nunchuk";
}

- (DOLVisualControllerStyle)currentStyle {
  if (!self.wii) return DOLVisualControllerStyleGameCube;
  NSString* ext = [self activeExtensionName].lowercaseString;
  if ([ext containsString:@"classic"]) return DOLVisualControllerStyleWiiClassic;
  return DOLVisualControllerStyleWiiNunchuk;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;

  UIBarButtonItem* legacyBtn = [[UIBarButtonItem alloc]
      initWithTitle:[self vtext:@"legacyList"] style:UIBarButtonItemStylePlain
      target:self action:@selector(returnToLegacyList)];
  legacyBtn.accessibilityIdentifier = @"dolphinVisualMapperLegacyListButton";
  UIBarButtonItem* resumeBtn = [[UIBarButtonItem alloc]
      initWithTitle:self.labels[@"resume"] ?: @"Resume" style:UIBarButtonItemStyleDone
      target:self action:@selector(resumePressed)];
  self.navigationItem.rightBarButtonItems = self.resumeGame ? @[resumeBtn, legacyBtn] : @[legacyBtn];

  UIStackView* rootStack = [[UIStackView alloc] init];
  rootStack.axis = UILayoutConstraintAxisVertical;
  rootStack.spacing = 8;
  rootStack.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:rootStack];

  // Top compact bar: GC/Wii switcher + extension/profile/player pills.
  UIStackView* topBar = [[UIStackView alloc] init];
  topBar.axis = UILayoutConstraintAxisHorizontal;
  topBar.spacing = 8;
  topBar.alignment = UIStackViewAlignmentCenter;
  topBar.distribution = UIStackViewDistributionFill;

  _typeControl = [[UISegmentedControl alloc] initWithItems:@[[self vtext:@"segGC"], [self vtext:@"segWii"]]];
  _typeControl.selectedSegmentIndex = self.wii ? 1 : 0;
  _typeControl.accessibilityIdentifier = @"dolphinVisualMapperTypeControl";
  [_typeControl addTarget:self action:@selector(typeSegmentChanged:) forControlEvents:UIControlEventValueChanged];
  [topBar addArrangedSubview:_typeControl];

  auto makePill = ^(NSString* ident, SEL action) {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.accessibilityIdentifier = ident;
    b.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    b.layer.cornerRadius = 10;
    b.layer.borderWidth = 1;
    b.layer.borderColor = [UIColor.systemIndigoColor colorWithAlphaComponent:0.55].CGColor;
    b.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    b.contentEdgeInsets = UIEdgeInsetsMake(6, 10, 6, 10);
#pragma clang diagnostic pop
    [b setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [b setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [b setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    return b;
  };

  _extButton = makePill(@"dolphinVisualMapperExtensionButton", @selector(extensionPillPressed));
  _profileButton = makePill(@"dolphinVisualMapperProfileButton", @selector(profilePillPressed));
  _playerButton = makePill(@"dolphinVisualMapperPlayerButton", @selector(playerPillPressed));
  [topBar addArrangedSubview:_extButton];
  [topBar addArrangedSubview:_profileButton];
  [topBar addArrangedSubview:_playerButton];
  [rootStack addArrangedSubview:topBar];

  _statusLabel = [[UILabel alloc] init];
  _statusLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
  _statusLabel.textColor = UIColor.secondaryLabelColor;
  _statusLabel.textAlignment = NSTextAlignmentCenter;
  _statusLabel.numberOfLines = 1;
  _statusLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
  [rootStack addArrangedSubview:_statusLabel];

  _canvasView = [[DOLControllerCanvasView alloc] init];
  _canvasView.translatesAutoresizingMaskIntoConstraints = NO;
  _canvasView.accessibilityIdentifier = @"dolphinVisualControllerCanvas";
  __weak DOLVisualControllerMapperController* weakSelf = self;
  _canvasView.onTapHotspot = ^(DOLVisualHotspotSpec* spec) {
    [weakSelf handleTapHotspot:spec];
  };
  [rootStack addArrangedSubview:_canvasView];

  _hintLabel = [[UILabel alloc] init];
  _hintLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
  _hintLabel.textColor = UIColor.tertiaryLabelColor;
  _hintLabel.textAlignment = NSTextAlignmentCenter;
  _hintLabel.text = [self vtext:@"tapHint"];
  [rootStack addArrangedSubview:_hintLabel];

  UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [rootStack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
    [rootStack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
    [rootStack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
    [rootStack.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-8],
    [_canvasView.heightAnchor constraintGreaterThanOrEqualToConstant:190],
  ]];

  for (NSNotificationName name in @[GCControllerDidConnectNotification, GCControllerDidDisconnectNotification]) {
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(controllerChanged) name:name object:nil];
  }
  [self rebuildCanvas];
}

- (void)viewWillAppear:(BOOL)animated {
  [super viewWillAppear:animated];
  [self reloadSnapshot];
}

- (void)viewWillDisappear:(BOOL)animated {
  [super viewWillDisappear:animated];
  [self stopListeningForInput];
}

- (void)dealloc {
  [self stopListeningForInput];
  [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)controllerChanged {
  DOLMenuOnMain(^{ [self reloadSnapshot]; });
}

- (void)returnToLegacyList {
  [self stopListeningForInput];
  [self.navigationController popViewControllerAnimated:YES];
}

- (void)resumePressed {
  [self stopListeningForInput];
  if (self.resumeGame) self.resumeGame();
}

- (void)typeSegmentChanged:(UISegmentedControl*)sender {
  self.wii = (sender.selectedSegmentIndex == 1);
  if (self.onModeChanged) self.onModeChanged(self.wii, self.slot);
  [self reloadSnapshot];
}

- (void)reloadSnapshot {
  if (_loading || !self.readSettings) {
    [self rebuildCanvas];
    return;
  }
  _loading = YES;
  __weak DOLVisualControllerMapperController* weakSelf = self;
  self.readSettings(self.wii, self.slot, ^(NSDictionary* data) {
    DOLMenuOnMain(^{
      DOLVisualControllerMapperController* strong = weakSelf;
      if (!strong) return;
      strong->_loading = NO;
      if ([data isKindOfClass:NSDictionary.class]) strong.snapshot = data;
      [strong rebuildCanvas];
    });
  });
}

- (NSDictionary*)controlEntryForId:(NSString*)cid {
  id controls = self.snapshot[@"controls"];
  if (![controls isKindOfClass:NSArray.class]) return nil;
  for (id item in (NSArray*)controls) {
    if ([item isKindOfClass:NSDictionary.class] && [item[@"id"] isEqual:cid]) return item;
  }
  return nil;
}

- (NSString*)expressionForControlId:(NSString*)cid {
  if ([cid isEqual:DOLShakeAssignmentControlId()]) {
    std::string exprs[3];
    int found = 0;
    for (int axis = 0; axis < 3; ++axis) {
      NSDictionary* entry = [self controlEntryForId:@(DolphinShakeAssignment::ControlId(axis))];
      id e = entry[@"expression"];
      if ([e isKindOfClass:NSString.class] && [(NSString*)e UTF8String]) {
        exprs[axis] = [(NSString*)e UTF8String];
        ++found;
      }
    }
    if (found != 3) return @"";
    const auto sum = DolphinShakeAssignment::Summarize(exprs[0], exprs[1], exprs[2], (int)self.slot);
    if (sum.mixed) return @"Mixed";
    return [NSString stringWithUTF8String:sum.input.c_str()] ?: @"";
  }
  NSDictionary* entry = [self controlEntryForId:cid];
  id expr = entry[@"expression"];
  return [expr isKindOfClass:NSString.class] ? (NSString*)expr : @"";
}

- (NSString*)clusterBadgeForControlIds:(NSArray<NSString*>*)ids {
  NSString* up = DOLFriendlyBindingBadge([self expressionForControlId:ids[0]]);
  if ([up isEqual:@"L↑"]) return @"L-Stick";
  if ([up isEqual:@"R↑"]) return @"R-Stick";
  if ([up isEqual:@"↑"]) return @"D-Pad";
  if ([up isEqual:@"↑/Sel"] || [up isEqual:@"Sel/↑"]) return @"D-Pad/Sel";
  return up;
}

- (void)rebuildCanvas {
  const DOLVisualControllerStyle style = [self currentStyle];
  self.title = style == DOLVisualControllerStyleGameCube ? [self vtext:@"navGC"]
      : (style == DOLVisualControllerStyleWiiClassic ? [self vtext:@"navClassic"] : [self vtext:@"navWii"]);
  _typeControl.selectedSegmentIndex = self.wii ? 1 : 0;

  _extButton.hidden = !self.wii;
  if (self.wii) {
    [_extButton setTitle:[self activeExtensionName] forState:UIControlStateNormal];
  }
  _profileButton.hidden = !self.shakeSession;
  if (self.shakeSession) {
    const auto active = DOLDetectControllerProfileFromSnapshot(self.snapshot, self.slot);
    NSString* detailKey = active == DolphinControllerProfiles::ProfileId::MarioKartWii
        ? @"mkwiiTitle"
        : (active == DolphinControllerProfiles::ProfileId::StandardPhysical ? @"standardTitle" : @"custom");
    [_profileButton setTitle:DOLControllerProfileText(detailKey, [self locale]) forState:UIControlStateNormal];
  }
  [_playerButton setTitle:[NSString stringWithFormat:@"%@%ld", [self vtext:@"playerPrefix"], (long)self.slot + 1]
                 forState:UIControlStateNormal];

  NSString* dev = [self.snapshot[@"device"] isKindOfClass:NSString.class] ? self.snapshot[@"device"] : @"";
  if ([dev hasPrefix:@"MFi/"]) {
    NSArray* comps = [dev componentsSeparatedByString:@"/"];
    NSString* shortDev = comps.count >= 3
        ? [[comps subarrayWithRange:NSMakeRange(2, comps.count - 2)] componentsJoinedByString:@"/"]
        : dev;
    _statusLabel.text = [NSString stringWithFormat:@"● %@ : %@", [self vtext:@"connected"], shortDev];
    _statusLabel.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:0.55 alpha:1.0];
  } else {
    _statusLabel.text = [NSString stringWithFormat:@"○ %@", [self vtext:@"touchOnly"]];
    _statusLabel.textColor = UIColor.secondaryLabelColor;
  }

  auto makeSpot = ^(NSString* title, NSArray<NSString*>* cids, CGRect nr, UIColor* fill, UIColor* accent, BOOL circle) {
    DOLVisualHotspotSpec* s = [DOLVisualHotspotSpec new];
    s.title = title;
    s.controlIds = cids;
    s.identifier = [NSString stringWithFormat:@"dolphinVisualButton.%@", cids.firstObject ?: title];
    s.badge = cids.count == 4
        ? [self clusterBadgeForControlIds:cids]
        : DOLFriendlyBindingBadge([self expressionForControlId:cids.firstObject]);
    s.normalizedRect = nr;
    s.fillColor = fill;
    s.accentColor = accent;
    s.circular = circle;
    return s;
  };

  UIColor* darkGray = [UIColor colorWithRed:0.17 green:0.18 blue:0.23 alpha:1.0];
  UIColor* lightSlate = [UIColor colorWithRed:0.28 green:0.30 blue:0.37 alpha:1.0];
  UIColor* gcGreen = [UIColor colorWithRed:0.10 green:0.56 blue:0.34 alpha:1.0];
  UIColor* gcRed = [UIColor colorWithRed:0.74 green:0.16 blue:0.20 alpha:1.0];
  UIColor* gcYellow = [UIColor colorWithRed:0.68 green:0.52 blue:0.06 alpha:1.0];
  UIColor* gcBlueZ = [UIColor colorWithRed:0.22 green:0.30 blue:0.74 alpha:1.0];
  UIColor* wiiBlue = [UIColor colorWithRed:0.12 green:0.46 blue:0.86 alpha:1.0];
  UIColor* indigo = UIColor.systemIndigoColor;

  NSMutableArray<DOLVisualHotspotSpec*>* spots = [NSMutableArray array];
  if (style == DOLVisualControllerStyleGameCube) {
    [spots addObject:makeSpot(@"L", @[@"Triggers/L"], CGRectMake(0.11, 0.02, 0.17, 0.14), lightSlate, UIColor.systemGrayColor, NO)];
    [spots addObject:makeSpot(@"R", @[@"Triggers/R"], CGRectMake(0.72, 0.02, 0.17, 0.14), lightSlate, UIColor.systemCyanColor, NO)];
    [spots addObject:makeSpot(@"Z", @[@"Buttons/Z"], CGRectMake(0.56, 0.05, 0.13, 0.13), gcBlueZ, UIColor.systemIndigoColor, NO)];
    [spots addObject:makeSpot([self vtext:@"mainStick"],
        @[@"Main Stick/Up", @"Main Stick/Down", @"Main Stick/Left", @"Main Stick/Right"],
        CGRectMake(0.13, 0.25, 0.20, 0.28), darkGray, UIColor.systemGray2Color, YES)];
    [spots addObject:makeSpot([self vtext:@"dpad"],
        @[@"D-Pad/Up", @"D-Pad/Down", @"D-Pad/Left", @"D-Pad/Right"],
        CGRectMake(0.24, 0.56, 0.18, 0.24), darkGray, UIColor.systemGrayColor, NO)];
    [spots addObject:makeSpot(@"Start", @[@"Buttons/Start"], CGRectMake(0.44, 0.36, 0.12, 0.16), lightSlate, UIColor.whiteColor, YES)];
    [spots addObject:makeSpot(@"Y", @[@"Buttons/Y"], CGRectMake(0.66, 0.20, 0.13, 0.14), lightSlate, UIColor.systemGray2Color, NO)];
    [spots addObject:makeSpot(@"X", @[@"Buttons/X"], CGRectMake(0.81, 0.33, 0.12, 0.17), lightSlate, UIColor.systemGray2Color, NO)];
    [spots addObject:makeSpot(@"A", @[@"Buttons/A"], CGRectMake(0.68, 0.35, 0.13, 0.20), gcGreen, UIColor.systemGreenColor, YES)];
    [spots addObject:makeSpot(@"B", @[@"Buttons/B"], CGRectMake(0.56, 0.42, 0.11, 0.16), gcRed, UIColor.systemRedColor, YES)];
    [spots addObject:makeSpot([self vtext:@"cStick"],
        @[@"C-Stick/Up", @"C-Stick/Down", @"C-Stick/Left", @"C-Stick/Right"],
        CGRectMake(0.56, 0.58, 0.18, 0.24), gcYellow, UIColor.systemYellowColor, YES)];
  } else if (style == DOLVisualControllerStyleWiiNunchuk) {
    // Nunchuk (left side)
    [spots addObject:makeSpot(@"C", @[@"Extension/Nunchuk/Buttons/C"], CGRectMake(0.06, 0.04, 0.14, 0.14), lightSlate, UIColor.systemGray2Color, NO)];
    [spots addObject:makeSpot(@"Z", @[@"Extension/Nunchuk/Buttons/Z"], CGRectMake(0.22, 0.04, 0.16, 0.14), wiiBlue, UIColor.systemCyanColor, NO)];
    [spots addObject:makeSpot([self vtext:@"stick"],
        @[@"Extension/Nunchuk/Stick/Up", @"Extension/Nunchuk/Stick/Down",
          @"Extension/Nunchuk/Stick/Left", @"Extension/Nunchuk/Stick/Right"],
        CGRectMake(0.11, 0.27, 0.22, 0.32), darkGray, UIColor.whiteColor, YES)];
    // Wii Remote (center-right)
    [spots addObject:makeSpot([self vtext:@"dpad"],
        @[@"D-Pad/Up", @"D-Pad/Down", @"D-Pad/Left", @"D-Pad/Right"],
        CGRectMake(0.54, 0.13, 0.20, 0.19), darkGray, UIColor.systemGray2Color, NO)];
    [spots addObject:makeSpot(@"A", @[@"Buttons/A"], CGRectMake(0.58, 0.34, 0.12, 0.17), wiiBlue, UIColor.whiteColor, YES)];
    [spots addObject:makeSpot(@"B", @[@"Buttons/B"], CGRectMake(0.81, 0.18, 0.16, 0.20), gcBlueZ, UIColor.systemCyanColor, NO)];
    if (self.shakeSession) {
      [spots addObject:makeSpot([self vtext:@"shake"], @[DOLShakeAssignmentControlId()],
          CGRectMake(0.81, 0.44, 0.16, 0.20), indigo, UIColor.systemTealColor, NO)];
    }
    [spots addObject:makeSpot(@"-", @[@"Buttons/-"], CGRectMake(0.50, 0.53, 0.09, 0.13), lightSlate, UIColor.systemGray2Color, YES)];
    [spots addObject:makeSpot(@"Home", @[@"Buttons/Home"], CGRectMake(0.60, 0.53, 0.09, 0.13), wiiBlue, UIColor.systemCyanColor, YES)];
    [spots addObject:makeSpot(@"+", @[@"Buttons/+"], CGRectMake(0.69, 0.53, 0.09, 0.13), lightSlate, UIColor.systemGray2Color, YES)];
    [spots addObject:makeSpot(@"1", @[@"Buttons/1"], CGRectMake(0.54, 0.70, 0.10, 0.14), darkGray, UIColor.whiteColor, YES)];
    [spots addObject:makeSpot(@"2", @[@"Buttons/2"], CGRectMake(0.66, 0.70, 0.10, 0.14), darkGray, UIColor.whiteColor, YES)];
  } else {
    // Wii Classic Controller
    [spots addObject:makeSpot(@"L", @[@"Extension/Classic/Triggers/L"], CGRectMake(0.08, 0.02, 0.15, 0.14), lightSlate, UIColor.systemGray2Color, NO)];
    [spots addObject:makeSpot(@"ZL", @[@"Extension/Classic/Buttons/ZL"], CGRectMake(0.25, 0.02, 0.14, 0.14), darkGray, UIColor.systemIndigoColor, NO)];
    [spots addObject:makeSpot(@"ZR", @[@"Extension/Classic/Buttons/ZR"], CGRectMake(0.61, 0.02, 0.14, 0.14), darkGray, UIColor.systemIndigoColor, NO)];
    [spots addObject:makeSpot(@"R", @[@"Extension/Classic/Triggers/R"], CGRectMake(0.77, 0.02, 0.15, 0.14), lightSlate, UIColor.systemCyanColor, NO)];
    [spots addObject:makeSpot([self vtext:@"dpad"],
        @[@"Extension/Classic/D-Pad/Up", @"Extension/Classic/D-Pad/Down",
          @"Extension/Classic/D-Pad/Left", @"Extension/Classic/D-Pad/Right"],
        CGRectMake(0.11, 0.25, 0.17, 0.25), darkGray, UIColor.systemGray2Color, NO)];
    [spots addObject:makeSpot([self vtext:@"leftStick"],
        @[@"Extension/Classic/Left Stick/Up", @"Extension/Classic/Left Stick/Down",
          @"Extension/Classic/Left Stick/Left", @"Extension/Classic/Left Stick/Right"],
        CGRectMake(0.24, 0.55, 0.18, 0.27), darkGray, UIColor.whiteColor, YES)];
    [spots addObject:makeSpot(@"-", @[@"Extension/Classic/Buttons/-"], CGRectMake(0.37, 0.34, 0.08, 0.14), lightSlate, UIColor.systemGray2Color, YES)];
    [spots addObject:makeSpot(@"Home", @[@"Extension/Classic/Buttons/Home"], CGRectMake(0.46, 0.34, 0.08, 0.14), wiiBlue, UIColor.systemCyanColor, YES)];
    [spots addObject:makeSpot(@"+", @[@"Extension/Classic/Buttons/+"], CGRectMake(0.55, 0.34, 0.08, 0.14), lightSlate, UIColor.systemGray2Color, YES)];
    [spots addObject:makeSpot(@"X", @[@"Extension/Classic/Buttons/X"], CGRectMake(0.73, 0.21, 0.10, 0.15), lightSlate, UIColor.whiteColor, YES)];
    [spots addObject:makeSpot(@"Y", @[@"Extension/Classic/Buttons/Y"], CGRectMake(0.65, 0.33, 0.10, 0.15), lightSlate, UIColor.whiteColor, YES)];
    [spots addObject:makeSpot(@"A", @[@"Extension/Classic/Buttons/A"], CGRectMake(0.81, 0.33, 0.10, 0.15), gcGreen, UIColor.systemGreenColor, YES)];
    [spots addObject:makeSpot(@"B", @[@"Extension/Classic/Buttons/B"], CGRectMake(0.73, 0.45, 0.10, 0.15), gcRed, UIColor.systemRedColor, YES)];
    [spots addObject:makeSpot([self vtext:@"rightStick"],
        @[@"Extension/Classic/Right Stick/Up", @"Extension/Classic/Right Stick/Down",
          @"Extension/Classic/Right Stick/Left", @"Extension/Classic/Right Stick/Right"],
        CGRectMake(0.58, 0.55, 0.18, 0.27), darkGray, UIColor.whiteColor, YES)];
  }
  _canvasView.style = style;
  _canvasView.hotspots = spots;
}

- (void)extensionPillPressed {
  id exts = self.snapshot[@"extensions"];
  if (![exts isKindOfClass:NSArray.class]) return;
  UIAlertController* sheet = [UIAlertController alertControllerWithTitle:[self vtext:@"extPrefix"]
      message:nil preferredStyle:UIAlertControllerStyleActionSheet];
  __weak DOLVisualControllerMapperController* weakSelf = self;
  for (id item in (NSArray*)exts) {
    if (![item isKindOfClass:NSDictionary.class]) continue;
    NSString* name = item[@"name"];
    if (![name isKindOfClass:NSString.class]) continue;
    BOOL selected = [item[@"selected"] boolValue];
    NSString* label = selected ? [NSString stringWithFormat:@"✓ %@", name] : name;
    [sheet addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
      NSDictionary* req = @{@"kind": @"extension", @"group": item[@"group"] ?: @"Extension",
                            @"index": item[@"index"] ?: @0, @"wii": @YES, @"slot": @(weakSelf.slot)};
      [weakSelf applyAndRefresh:req];
    }]];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:[self vtext:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = _extButton;
  sheet.popoverPresentationController.sourceRect = _extButton.bounds;
  [self presentViewController:sheet animated:YES completion:nil];
}

- (void)profilePillPressed {
  NSString* locale = [self locale];
  const BOOL hasPhysical = DOLHasPhysicalControllerInSnapshot(self.snapshot);
  const auto active = DOLDetectControllerProfileFromSnapshot(self.snapshot, self.slot);
  UIAlertController* sheet = [UIAlertController alertControllerWithTitle:DOLControllerProfileText(@"row", locale)
      message:hasPhysical ? DOLControllerProfileText(@"mkwiiSubtitle", locale)
                          : DOLControllerProfileText(@"connectController", locale)
      preferredStyle:UIAlertControllerStyleActionSheet];
  __weak DOLVisualControllerMapperController* weakSelf = self;
  if (hasPhysical) {
    NSString* mkTitle = active == DolphinControllerProfiles::ProfileId::MarioKartWii
        ? [@"✓ " stringByAppendingString:DOLControllerProfileText(@"mkwiiTitle", locale)]
        : DOLControllerProfileText(@"mkwiiTitle", locale);
    [sheet addAction:[UIAlertAction actionWithTitle:mkTitle style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
      [weakSelf applyAndRefresh:@{@"kind": DOLControllerProfileKind(), @"profile": @"mkwii",
                                  @"wii": @(weakSelf.wii), @"slot": @(weakSelf.slot)}];
    }]];
    NSString* stdTitle = active == DolphinControllerProfiles::ProfileId::StandardPhysical
        ? [@"✓ " stringByAppendingString:DOLControllerProfileText(@"standardTitle", locale)]
        : DOLControllerProfileText(@"standardTitle", locale);
    [sheet addAction:[UIAlertAction actionWithTitle:stdTitle style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
      [weakSelf applyAndRefresh:@{@"kind": DOLControllerProfileKind(), @"profile": @"standard_physical",
                                  @"wii": @(weakSelf.wii), @"slot": @(weakSelf.slot)}];
    }]];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:[self vtext:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = _profileButton;
  sheet.popoverPresentationController.sourceRect = _profileButton.bounds;
  [self presentViewController:sheet animated:YES completion:nil];
}

- (void)playerPillPressed {
  UIAlertController* sheet = [UIAlertController alertControllerWithTitle:self.labels[@"player"] ?: @"Player"
      message:nil preferredStyle:UIAlertControllerStyleActionSheet];
  __weak DOLVisualControllerMapperController* weakSelf = self;
  for (NSInteger p = 0; p < 4; ++p) {
    NSString* title = [NSString stringWithFormat:@"%@%@%ld",
        p == self.slot ? @"✓ " : @"", [self vtext:@"playerPrefix"], (long)p + 1];
    [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
      weakSelf.slot = p;
      if (weakSelf.onModeChanged) weakSelf.onModeChanged(weakSelf.wii, weakSelf.slot);
      [weakSelf reloadSnapshot];
    }]];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:[self vtext:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = _playerButton;
  sheet.popoverPresentationController.sourceRect = _playerButton.bounds;
  [self presentViewController:sheet animated:YES completion:nil];
}

- (void)handleTapHotspot:(DOLVisualHotspotSpec*)spec {
  if (_loading || self.presentedViewController) return;
  if (spec.controlIds.count == 4) {
    NSArray<NSString*>* dirTitles = @[
      [NSString stringWithFormat:@"↑ %@", [self vtext:@"up"]],
      [NSString stringWithFormat:@"↓ %@", [self vtext:@"down"]],
      [NSString stringWithFormat:@"← %@", [self vtext:@"left"]],
      [NSString stringWithFormat:@"→ %@", [self vtext:@"right"]],
    ];
    UIAlertController* sheet = [UIAlertController alertControllerWithTitle:spec.title
        message:[self vtext:@"chooseDirection"] preferredStyle:UIAlertControllerStyleActionSheet];
    __weak DOLVisualControllerMapperController* weakSelf = self;
    for (NSUInteger i = 0; i < 4; ++i) {
      NSString* cid = spec.controlIds[i];
      NSString* cur = DOLFriendlyBindingBadge([self expressionForControlId:cid]);
      NSString* rowTitle = [NSString stringWithFormat:@"%@  (%@)", dirTitles[i], cur];
      [sheet addAction:[UIAlertAction actionWithTitle:rowTitle style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
        [weakSelf presentRemapModalForControlId:cid displayTitle:[NSString stringWithFormat:@"%@ — %@", spec.title, dirTitles[i]]];
      }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:[self vtext:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = _canvasView;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(_canvasView.bounds), CGRectGetMidY(_canvasView.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
    return;
  }
  if (spec.controlIds.count == 1) {
    [self presentRemapModalForControlId:spec.controlIds.firstObject displayTitle:spec.title];
  }
}

- (NSSet<NSString*>*)currentPressedPhysicalInputs {
  NSMutableSet<NSString*>* pressed = [NSMutableSet set];
  for (GCController* gc in [GCController controllers]) {
    GCExtendedGamepad* pad = gc.extendedGamepad;
    if (pad) {
      if (pad.buttonA.pressed) [pressed addObject:@"Button A"];
      if (pad.buttonB.pressed) [pressed addObject:@"Button B"];
      if (pad.buttonX.pressed) [pressed addObject:@"Button X"];
      if (pad.buttonY.pressed) [pressed addObject:@"Button Y"];
      if (pad.leftShoulder.pressed) [pressed addObject:@"L Shoulder"];
      if (pad.rightShoulder.pressed) [pressed addObject:@"R Shoulder"];
      if (pad.leftTrigger.value > 0.35f) [pressed addObject:@"L Trigger"];
      if (pad.rightTrigger.value > 0.35f) [pressed addObject:@"R Trigger"];
      if (pad.dpad.up.pressed) [pressed addObject:@"D-Pad Up"];
      if (pad.dpad.down.pressed) [pressed addObject:@"D-Pad Down"];
      if (pad.dpad.left.pressed) [pressed addObject:@"D-Pad Left"];
      if (pad.dpad.right.pressed) [pressed addObject:@"D-Pad Right"];
      if (pad.buttonMenu.pressed) [pressed addObject:@"Menu"];
      if (pad.buttonOptions.pressed) [pressed addObject:@"Options"];
      if (pad.buttonHome.pressed) [pressed addObject:@"Home"];
      if (pad.leftThumbstickButton.pressed) [pressed addObject:@"L Stick"];
      if (pad.rightThumbstickButton.pressed) [pressed addObject:@"R Stick"];
      if (pad.leftThumbstick.yAxis.value > 0.65f) [pressed addObject:@"L Stick Y+"];
      if (pad.leftThumbstick.yAxis.value < -0.65f) [pressed addObject:@"L Stick Y-"];
      if (pad.leftThumbstick.xAxis.value > 0.65f) [pressed addObject:@"L Stick X+"];
      if (pad.leftThumbstick.xAxis.value < -0.65f) [pressed addObject:@"L Stick X-"];
      if (pad.rightThumbstick.yAxis.value > 0.65f) [pressed addObject:@"R Stick Y+"];
      if (pad.rightThumbstick.yAxis.value < -0.65f) [pressed addObject:@"R Stick Y-"];
      if (pad.rightThumbstick.xAxis.value > 0.65f) [pressed addObject:@"R Stick X+"];
      if (pad.rightThumbstick.xAxis.value < -0.65f) [pressed addObject:@"R Stick X-"];
      if (@available(iOS 14.5, *)) {
        if ([pad isKindOfClass:GCDualSenseGamepad.class] && ((GCDualSenseGamepad*)pad).touchpadButton.pressed)
          [pressed addObject:@"Touchpad"];
      }
      if ([pad isKindOfClass:GCDualShockGamepad.class] && ((GCDualShockGamepad*)pad).touchpadButton.pressed)
        [pressed addObject:@"Touchpad"];
    } else if (gc.microGamepad) {
      GCMicroGamepad* micro = gc.microGamepad;
      if (micro.buttonA.pressed) [pressed addObject:@"Button A"];
      if (micro.buttonX.pressed) [pressed addObject:@"Button X"];
      if (micro.buttonMenu.pressed) [pressed addObject:@"Menu"];
      if (micro.dpad.up.pressed) [pressed addObject:@"D-Pad Up"];
      if (micro.dpad.down.pressed) [pressed addObject:@"D-Pad Down"];
      if (micro.dpad.left.pressed) [pressed addObject:@"D-Pad Left"];
      if (micro.dpad.right.pressed) [pressed addObject:@"D-Pad Right"];
    }
  }
  return pressed;
}

- (NSString*)formatExpressionForInputName:(NSString*)inputName controlId:(NSString*)controlId {
  NSString* currentDevice = [self.snapshot[@"device"] isKindOfClass:NSString.class] ? self.snapshot[@"device"] : @"";
  NSString* token = nil;
  if ([currentDevice hasPrefix:@"MFi/"]) {
    token = [NSString stringWithFormat:@"`%@`", inputName];
  } else {
    NSString* firstMfi = nil;
    id devices = self.snapshot[@"devices"];
    if ([devices isKindOfClass:NSArray.class]) {
      for (id item in (NSArray*)devices) {
        if ([item isKindOfClass:NSDictionary.class] && [item[@"name"] isKindOfClass:NSString.class] &&
            [(NSString*)item[@"name"] hasPrefix:@"MFi/"]) {
          firstMfi = item[@"name"];
          break;
        }
      }
    }
    token = firstMfi.length
        ? [NSString stringWithFormat:@"`%@:%@`", firstMfi, inputName]
        : [NSString stringWithFormat:@"`%@`", inputName];
  }
  const BOOL isDigitalTrigger =
      [controlId isEqual:@"Triggers/L"] || [controlId isEqual:@"Triggers/R"] ||
      [controlId isEqual:@"Extension/Classic/Triggers/L"] || [controlId isEqual:@"Extension/Classic/Triggers/R"] ||
      [controlId hasPrefix:@"Buttons/"] || [controlId hasPrefix:@"Extension/Nunchuk/Buttons/"] ||
      [controlId hasPrefix:@"Extension/Classic/Buttons/"];
  if (isDigitalTrigger && ([inputName isEqual:@"L Trigger"] || [inputName isEqual:@"R Trigger"])) {
    return [NSString stringWithFormat:@"%@ > 0.25", token];
  }
  return token;
}

- (NSDictionary*)requestForControlId:(NSString*)cid expression:(NSString*)expression {
  if ([cid isEqual:DOLShakeAssignmentControlId()]) {
    return @{@"kind": DOLShakeAssignmentKind(), @"expression": expression,
             @"wii": @(self.wii), @"slot": @(self.slot)};
  }
  return @{@"kind": @"binding", @"id": cid, @"expression": expression,
           @"wii": @(self.wii), @"slot": @(self.slot)};
}

- (void)stopListeningForInput {
  [_listenTimer invalidate];
  _listenTimer = nil;
  _baselinePressed = nil;
  _listenAlert = nil;
}

- (void)applyAndRefresh:(NSDictionary*)request {
  if (_loading || !self.applySettings || !DOLSerializeMenuRequest(request)) return;
  _loading = YES;
  self.view.userInteractionEnabled = NO;
  __weak DOLVisualControllerMapperController* weakSelf = self;
  self.applySettings(request, ^(BOOL success) {
    DOLMenuOnMain(^{
      DOLVisualControllerMapperController* strong = weakSelf;
      if (!strong) return;
      strong->_loading = NO;
      strong.view.userInteractionEnabled = YES;
      if (success) {
        UIImpactFeedbackGenerator* haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [haptic impactOccurred];
      }
      [strong reloadSnapshot];
    });
  });
}

- (void)presentRemapModalForControlId:(NSString*)controlId displayTitle:(NSString*)displayTitle {
  [self stopListeningForInput];
  NSString* currentExpr = [self expressionForControlId:controlId];
  NSString* currentFriendly = currentExpr.length ? DOLFriendlyBindingBadge(currentExpr) : [self vtext:@"unassigned"];
  BOOL hasLiveController = NO;
  for (GCController* gc in [GCController controllers]) {
    if (gc.extendedGamepad || gc.microGamepad) { hasLiveController = YES; break; }
  }
  NSString* message = [NSString stringWithFormat:@"%@ : %@\n\n%@",
      [self vtext:@"current"], currentFriendly,
      hasLiveController ? [self vtext:@"pressPrompt"] : [self vtext:@"noGamepadPrompt"]];
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:displayTitle
      message:message preferredStyle:UIAlertControllerStyleAlert];

  __weak DOLVisualControllerMapperController* weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:[self vtext:@"fallbackList"]
      style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
    DOLVisualControllerMapperController* strong = weakSelf;
    if (!strong) return;
    [strong stopListeningForInput];
    NSDictionary* binding = [controlId isEqual:DOLShakeAssignmentControlId()]
        ? @{@"id": DOLShakeAssignmentControlId(), @"group": @"Shake", @"name": @"X/Y/Z"}
        : ([strong controlEntryForId:controlId] ?: @{@"id": controlId, @"group": @"", @"name": displayTitle});
    if (strong.openLegacyBinding) strong.openLegacyBinding(binding, strong.wii, strong.slot, strong.snapshot);
  }]];
  [alert addAction:[UIAlertAction actionWithTitle:[self vtext:@"clear"]
      style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction* a) {
    DOLVisualControllerMapperController* strong = weakSelf;
    if (!strong) return;
    [strong stopListeningForInput];
    [strong applyAndRefresh:[strong requestForControlId:controlId expression:@""]];
  }]];
  [alert addAction:[UIAlertAction actionWithTitle:[self vtext:@"cancel"]
      style:UIAlertActionStyleCancel handler:^(__unused UIAlertAction* a) {
    [weakSelf stopListeningForInput];
  }]];

  _listenAlert = alert;
  if (hasLiveController) {
    _baselinePressed = [[self currentPressedPhysicalInputs] mutableCopy];
    _listenTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 60.0) repeats:YES block:^(__unused NSTimer* t) {
      DOLVisualControllerMapperController* strong = weakSelf;
      if (!strong || !strong->_listenAlert) {
        [t invalidate];
        return;
      }
      NSSet<NSString*>* now = [strong currentPressedPhysicalInputs];
      // Once a previously-held button is released, allow it to be pressed again.
      NSMutableSet<NSString*>* released = [NSMutableSet set];
      for (NSString* held in strong->_baselinePressed) {
        if (![now containsObject:held]) [released addObject:held];
      }
      [strong->_baselinePressed minusSet:released];
      for (NSString* inputName in now) {
        if ([strong->_baselinePressed containsObject:inputName]) continue;
        UIAlertController* activeAlert = strong->_listenAlert;
        [strong stopListeningForInput];
        NSString* expr = [strong formatExpressionForInputName:inputName controlId:controlId];
        NSDictionary* req = [strong requestForControlId:controlId expression:expr];
        [activeAlert dismissViewControllerAnimated:YES completion:^{
          [strong applyAndRefresh:req];
        }];
        return;
      }
    }];
  }
  [self presentViewController:alert animated:YES completion:nil];
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
  const UIInterfaceOrientationMask session = DOLOrientationGameMask();
  return session != 0 ? session : UIInterfaceOrientationMaskLandscape;
}

@end

@interface DolphinSessionMenu ()
@property(nonatomic, assign) DOLMenuPage page;
@property(nonatomic, copy) NSDictionary* snapshot;
@property(nonatomic, copy) NSArray<NSDictionary*>* choices;
@property(nonatomic, copy) NSDictionary* binding;
@property(nonatomic, weak) DolphinSessionMenu* returnPage;
@property(nonatomic, assign) BOOL loading;
@property(nonatomic, copy) NSString* stateMessage;
@property(nonatomic, copy) NSDictionary* recordingSnapshot;
@property(nonatomic, copy) NSDictionary* cheatsSnapshot;
// Wii game session, taken from the root page; GameCube sessions never show
// the composite Shake row, whichever controller page is browsed.
@property(nonatomic, assign) BOOL shakeSession;
- (UINavigationBarAppearance*)modernNavigationAppearance;
- (void)reloadCheats;
@end

@implementation DolphinSessionMenu

- (instancetype)init {
  self = [super initWithStyle:UITableViewStyleInsetGrouped];
  if (self) self.stateActionsAvailable = YES;
  return self;
}

- (NSArray<NSString*>*)rootKeys {
  NSMutableArray* keys = [NSMutableArray arrayWithArray:@[@"graphics", @"hacks", @"cheats", @"controls", @"console"]];
  // Build 484: the touch controls page follows Controls when the session offers the editor.
  if (self.openTouchEditor) [keys insertObject:@"touchControls" atIndex:[keys indexOfObject:@"controls"] + 1];
  if (self.openNetPlay) [keys insertObject:@"netplay" atIndex:[keys indexOfObject:@"console"] + 1];
  if (self.makeTranslationSettings) [keys insertObject:@"translation" atIndex:[keys indexOfObject:@"console"] + 1];
  if (self.stateActionsAvailable) [keys addObjectsFromArray:@[@"saveState", @"loadState"]];
  if (self.readRecording) [keys addObject:@"recording"];
  [keys addObjectsFromArray:@[@"resume", @"quit"]];
  return keys;
}

- (NSString*)text:(NSString*)key {
  if ([key isEqual:@"downloadGecko"]) return NeoCheatText(@"downloadCatalogs",self.labels[@"__locale"]);
  // Build 484 texts come from TouchLayoutLocale (Dart), prefixed "touch.".
  if ([key isEqual:@"touchControls"]) return self.labels[@"touch.touchControls"] ?: @"Touch controls";
  if ([key isEqual:@"netplay"]) return self.labels[@"netplay.title"] ?: @"Netplay";
  if ([key isEqual:@"translation"]) return RBTranslationMenuTitle(self.labels[@"__locale"]);
  return self.labels[key] ?: key;
}

- (NSDictionary*)directCheatState:(NSDictionary*)raw {
  NSMutableArray* items=[NSMutableArray array];
  for(NSString* type in @[@"gecko",@"actionReplay"])for(NSDictionary* entry in raw[type]) {
    NSMutableDictionary* item=[entry mutableCopy];item[@"type"]=type;
    item[@"key"]=[NSString stringWithFormat:@"%@|%@",type,entry[@"name"] ?: @""];
    item[@"enabled"]=@([entry[@"enabled"] boolValue] && [raw[@"masterEnabled"] boolValue]); [items addObject:item];
  }
  NSMutableDictionary* identity=[raw mutableCopy] ?: [NSMutableDictionary dictionary];identity[@"wii"]=@(self.wii);
  return @{@"identity":NeoUnifiedEngineIdentity(identity,NO),@"items":items,
      @"available":raw[@"available"] ?: @NO,@"hardcore":raw[@"hardcore"] ?: @NO};
}
- (void)clearDormantCheats:(NSArray*)items index:(NSUInteger)index completion:(void (^)(BOOL))done {
  if(index>=items.count){done(YES);return;}
  NSDictionary* item=items[index];__weak DolphinSessionMenu* weakSelf=self;
  self.performCheatCommand(@{@"kind":@"toggle",@"type":item[@"type"],@"index":item[@"index"],@"enabled":@NO},^(BOOL ok,NSDictionary* result){
    if(!ok){done(NO);return;}[weakSelf clearDormantCheats:items index:index+1 completion:done];
  });
}
- (UIViewController*)directCheats {
  NeoUnifiedCheatList* list=[NeoUnifiedCheatList new];list.locale=self.labels[@"__locale"];list.engine=@"dolphin";
  NSString* locale=list.locale;
  __weak DolphinSessionMenu* weakSelf=self;
  list.readState=^(void (^done)(NSDictionary*)){weakSelf.readCheats(^(NSDictionary* state){done([weakSelf directCheatState:state]);});};
  list.accepts=^BOOL(NSDictionary* program){return bool(NeoUnifiedNativeProgram(program,NO));};
  list.install=^(NSDictionary* game,NSArray* programs,void (^done)(NSDictionary*,NSError*)) {
    DolphinSessionMenu* menu=weakSelf;if(!menu){done(nil,NeoUnifiedNativeError(nil,locale));return;}
    menu.readCheats(^(NSDictionary* current){
      NSDictionary* request=NeoUnifiedNativeRequest(game,programs,current,NO);
      if(![request[@"success"] boolValue]){done(nil,NeoUnifiedNativeError(request,locale));return;}
      auto parsed=NeoUnifiedNativeProgram(programs.lastObject,NO);
      NSString* type=parsed && !parsed.entries.empty()?NeoString(parsed.entries.front().type):@"";
      menu.performCheatCommand(request,^(BOOL ok,NSDictionary* result){
        if(!ok){done(nil,NeoUnifiedNativeError(result,locale));return;}
        menu.readCheats(^(NSDictionary* after){
          NSDictionary* found=nil;NSString* name=NeoField(result,@"unifiedDisplayName");
          if(NeoIdentityMatches(current,after,NO))for(NSDictionary* item in [menu directCheatState:after][@"items"])
            if([item[@"type"] isEqual:type] && ([item[@"name"] isEqual:name] || [item[@"name"] hasPrefix:[name stringByAppendingString:@" ["]])){found=item;break;}
          done(found,found?nil:NeoUnifiedNativeError(nil,locale));
        });
      });
    });
  };
  list.setEnabled=^(NSDictionary* item,BOOL enabled,void (^done)(BOOL)) {
    DolphinSessionMenu* menu=weakSelf;if(!menu){done(NO);return;}
    // Indexes can change after an import. Resolve the stable type/name again.
    menu.readCheats(^(NSDictionary* current){
      NSDictionary* found=nil;for(NSDictionary* candidate in [menu directCheatState:current][@"items"])
        if([candidate[@"key"] isEqual:item[@"key"]]){found=candidate;break;}
      if(!found){done(NO);return;}
      NSDictionary* request=@{@"kind":@"toggle",@"type":found[@"type"],@"index":found[@"index"],@"enabled":@(enabled)};
      void (^change)(void)=^{menu.performCheatCommand(request,^(BOOL ok,NSDictionary* result){done(ok);});};
      if(enabled){
        NSMutableArray* dormant=[NSMutableArray array];
        if(![current[@"masterEnabled"] boolValue])for(NSString* type in @[@"gecko",@"actionReplay"])for(NSDictionary* entry in current[type])
          if([entry[@"enabled"] boolValue]){NSMutableDictionary* off=[entry mutableCopy];off[@"type"]=type;[dormant addObject:off];}
        [menu clearDormantCheats:dormant index:0 completion:^(BOOL cleared){
          if(!cleared){done(NO);return;}
          menu.performCheatCommand(@{@"kind":@"master",@"enabled":@YES},^(BOOL ok,NSDictionary* result){if(ok)change();else done(NO);});
        }];
      }else change();
    });
  };
  list.importAction=^(UIViewController* presenter){
    DolphinSessionMenu* menu=weakSelf;menu.readCheats(^(NSDictionary* state){DOLMenuOnMain(^{
      if(![state[@"available"] boolValue] || [state[@"hardcore"] boolValue])return;
      DOLManualCheatEditor* editor=[DOLManualCheatEditor new];editor.ps2=NO;editor.localeIdentifier=menu.labels[@"__locale"];
      editor.identity=state;editor.openDocumentOnAppear=YES;editor.importMode=YES;
      editor.saveCheat=^(NSDictionary* request,void (^done)(NSDictionary*)){menu.performCheatCommand(request,^(BOOL ok,NSDictionary* result){done(result ?: NeoCheatFailure(@"writeFailed"));});};
      [presenter.navigationController pushViewController:editor animated:YES];
    });});
  };
  return list;
}

- (void)openUnifiedCheatCatalogue {
  if (self.loading || !self.readCheats || !self.performCheatCommand) return;
  self.loading = YES;
  __weak DolphinSessionMenu* weakSelf = self;
  self.readCheats(^(NSDictionary* state) { DOLMenuOnMain(^{
    DolphinSessionMenu* menu = weakSelf;
    if (!menu) return;
    menu.loading = NO;
    NSString* locale = menu.labels[@"__locale"] ?: @"en";
    if (![state[@"available"] boolValue] || [state[@"hardcore"] boolValue]) {
      menu.navigationItem.prompt = NeoCheatText([state[@"hardcore"] boolValue] ? @"hardcore" : @"sessionChanged",locale);
      return;
    }
    NSMutableDictionary* snapshot = [state mutableCopy]; snapshot[@"wii"] = @(menu.wii);
    [NeoUnifiedCheatBrowser presentFrom:menu identity:NeoUnifiedEngineIdentity(snapshot,NO)
        engine:@"dolphin" locale:locale
        accepts:^BOOL(NSDictionary* program) { return bool(NeoUnifiedNativeProgram(program,NO)); }
        importHandler:^(NSDictionary* game, NSArray* programs, void (^finished)(NSError*)) {
      DolphinSessionMenu* owner = weakSelf;
      if (!owner || !owner.readCheats || !owner.performCheatCommand) {
        finished(NeoUnifiedNativeError(NeoCheatFailure(@"sessionChanged"),locale)); return;
      }
      owner.readCheats(^(NSDictionary* current) {
        if (!NeoIdentityMatches(state,current,NO)) {
          finished(NeoUnifiedNativeError(NeoCheatFailure(@"sessionChanged"),locale)); return;
        }
        NSDictionary* request = NeoUnifiedNativeRequest(game,programs,current,NO);
        if (![request[@"success"] boolValue]) { finished(NeoUnifiedNativeError(request,locale)); return; }
        owner.performCheatCommand(request,^(BOOL success, NSDictionary* result) {
          finished(NeoUnifiedNativeError(result ?: NeoCheatFailure(@"writeFailed"),locale));
          DOLMenuOnMain(^{ [weakSelf reloadCheats]; });
        });
      });
    }];
  }); });
}

// Controls page of a Wii game: section 1 is the composite Shake row, so the
// per-control bindings move to section 2. Section 0 is unchanged.
- (BOOL)showsShakeAssignment {
  return self.page == DOLMenuControls && self.wii && self.shakeSession;
}

- (NSInteger)bindingsSection {
  return [self showsShakeAssignment] ? 2 : 1;
}

- (BOOL)isShakeAssignmentSection:(NSInteger)section {
  return [self showsShakeAssignment] && section == 1;
}

- (NSString*)shakeAssignmentDetail {
  NSArray* controls = [self.snapshot[@"controls"] isKindOfClass:NSArray.class] ? self.snapshot[@"controls"] : @[];
  std::string expressions[3];
  int found = 0;
  for (int axis = 0; axis < 3; ++axis) {
    NSString* identifier = @(DolphinShakeAssignment::ControlId(axis));
    for (id control in controls) {
      if (![control isKindOfClass:NSDictionary.class] || ![control[@"id"] isEqual:identifier]) continue;
      id expression = control[@"expression"];
      if ([expression isKindOfClass:NSString.class] && [expression UTF8String]) {
        expressions[axis] = [expression UTF8String];
        ++found;
      }
      break;
    }
  }
  if (found != 3) return nil;
  const DolphinShakeAssignment::Summary summary = DolphinShakeAssignment::Summarize(
      expressions[0], expressions[1], expressions[2], (int)self.slot);
  if (summary.mixed) return [self text:@"shakeMixed"];
  if (summary.input.empty()) return [self text:@"unassigned"];
  return [NSString stringWithUTF8String:summary.input.c_str()];
}

- (NSString*)controlLabel:(NSString*)value {
  NSMutableArray* translated = [NSMutableArray array];
  for (NSString* component in [value componentsSeparatedByString:@"/"])
    if (component.length) [translated addObject:[self text:component]];
  return [translated componentsJoinedByString:@" / "];
}

- (void)importCheatFilePressed {[self openManualCheatEditor:YES];}
- (void)openManualCheatEditor:(BOOL)importFile {
  if(self.loading || !self.performCheatCommand || !self.cheatsSnapshot || self.navigationController.topViewController!=self)return;
      if([self.cheatsSnapshot[@"hardcore"] boolValue]) {
        self.navigationItem.prompt=NeoCheatText(@"hardcore",self.labels[@"__locale"]);return;
      }
      DOLManualCheatEditor* editor=[DOLManualCheatEditor new];
      editor.localeIdentifier=self.labels[@"__locale"]?:@"en";
      editor.identity=self.cheatsSnapshot;editor.ps2=NO;editor.openDocumentOnAppear=importFile;editor.importMode=importFile;
      __weak DolphinSessionMenu* weakMenu=self;
      editor.saveCheat=^(NSDictionary* value,void (^completion)(NSDictionary*)) {
        DolphinSessionMenu* menu=weakMenu;
        if(!menu){completion(NeoCheatFailure(@"sessionChanged"));return;}
        NSMutableDictionary* request=[value mutableCopy];request[@"kind"]=@"import";
        menu.performCheatCommand(request,^(BOOL success,NSDictionary* result){completion(result?:NeoCheatFailure(@"writeFailed"));});
      };
      editor.savedResult=^(NSDictionary* result){
        weakMenu.stateMessage=NeoCheatBatchResult(result,weakMenu.labels[@"__locale"]);
        weakMenu.navigationItem.prompt=weakMenu.stateMessage;
        [weakMenu reloadCheats];
      };
      [self.navigationController pushViewController:editor animated:YES];return;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.navigationController.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
  self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
  self.tableView.opaque = YES;
  self.tableView.sectionFooterHeight = UITableViewAutomaticDimension;
  self.tableView.estimatedSectionFooterHeight = 100;
  self.tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
  self.tableView.separatorColor = [UIColor.separatorColor colorWithAlphaComponent:0.35];
  self.tableView.sectionHeaderTopPadding = 12;
  self.navigationController.navigationBar.prefersLargeTitles = NO;
  self.navigationController.navigationBar.tintColor = UIColor.systemIndigoColor;
  self.navigationController.navigationBar.standardAppearance = [self modernNavigationAppearance];
  self.navigationController.navigationBar.scrollEdgeAppearance = self.navigationController.navigationBar.standardAppearance;
  self.navigationItem.backButtonTitle = [self text:@"back"];
  self.tableView.rowHeight = UITableViewAutomaticDimension;
  self.tableView.estimatedRowHeight = 56;
  if (self.page == DOLMenuRoot) self.title = self.gameTitle.length ? self.gameTitle : @"Dolphin";
  self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
      initWithTitle:[self text:@"resume"] style:UIBarButtonItemStyleDone
      target:self action:@selector(resumePressed)];
  if(self.page==DOLMenuCheats) {
    UIBarButtonItem* file=[[UIBarButtonItem alloc] initWithTitle:NeoCheatText(@"importFile",self.labels[@"__locale"])
        style:UIBarButtonItemStylePlain target:self action:@selector(importCheatFilePressed)];
    file.accessibilityIdentifier=@"cheatImportFromMenu";
    self.navigationItem.rightBarButtonItems=@[self.navigationItem.rightBarButtonItem,file];
  }
  if (self.page == DOLMenuControls) {
    for (NSNotificationName name in @[GCControllerDidConnectNotification, GCControllerDidDisconnectNotification]) {
      [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(controllerConnectionChanged) name:name object:nil];
    }
    [self installVisualControllerHeader];
  }
}

- (void)installVisualControllerHeader {
  CGFloat width = MAX(300.0, self.view.bounds.size.width);
  UIView* container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 86)];
  container.backgroundColor = UIColor.clearColor;

  UIButton* card = [UIButton buttonWithType:UIButtonTypeSystem];
  card.accessibilityIdentifier = @"dolphinVisualControllerMapperButton";
  card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
  card.layer.cornerRadius = 14;
  card.layer.borderWidth = 1.25;
  card.layer.borderColor = [UIColor.systemIndigoColor colorWithAlphaComponent:0.55].CGColor;
  card.translatesAutoresizingMaskIntoConstraints = NO;
  [card addTarget:self action:@selector(openVisualControllerMapper) forControlEvents:UIControlEventTouchUpInside];

  UIImageView* icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"gamecontroller.fill"]];
  icon.tintColor = UIColor.systemIndigoColor;
  icon.contentMode = UIViewContentModeScaleAspectFit;
  icon.translatesAutoresizingMaskIntoConstraints = NO;
  icon.userInteractionEnabled = NO;

  UILabel* titleLabel = [[UILabel alloc] init];
  titleLabel.text = DOLVisualMapperText(@"cardTitle", self.labels[@"__locale"]);
  titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
  titleLabel.textColor = UIColor.labelColor;
  titleLabel.numberOfLines = 1;
  titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
  titleLabel.userInteractionEnabled = NO;

  UILabel* subLabel = [[UILabel alloc] init];
  subLabel.text = DOLVisualMapperText(@"cardSubtitle", self.labels[@"__locale"]);
  subLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
  subLabel.textColor = UIColor.secondaryLabelColor;
  subLabel.numberOfLines = 2;
  subLabel.translatesAutoresizingMaskIntoConstraints = NO;
  subLabel.userInteractionEnabled = NO;

  UIImageView* chevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
  chevron.tintColor = UIColor.tertiaryLabelColor;
  chevron.contentMode = UIViewContentModeScaleAspectFit;
  chevron.translatesAutoresizingMaskIntoConstraints = NO;
  chevron.userInteractionEnabled = NO;

  [card addSubview:icon];
  [card addSubview:titleLabel];
  [card addSubview:subLabel];
  [card addSubview:chevron];
  [container addSubview:card];

  [NSLayoutConstraint activateConstraints:@[
    [card.topAnchor constraintEqualToAnchor:container.topAnchor constant:10],
    [card.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-4],
    [card.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:16],
    [card.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-16],
    [icon.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
    [icon.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
    [icon.widthAnchor constraintEqualToConstant:28],
    [icon.heightAnchor constraintEqualToConstant:28],
    [chevron.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
    [chevron.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
    [chevron.widthAnchor constraintEqualToConstant:12],
    [titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:11],
    [titleLabel.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:12],
    [titleLabel.trailingAnchor constraintEqualToAnchor:chevron.leadingAnchor constant:-10],
    [subLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
    [subLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
    [subLabel.trailingAnchor constraintEqualToAnchor:titleLabel.trailingAnchor],
    [subLabel.bottomAnchor constraintLessThanOrEqualToAnchor:card.bottomAnchor constant:-10],
  ]];
  self.tableView.tableHeaderView = container;
}

- (void)openVisualControllerMapper {
  if (self.loading || !self.navigationController) return;
  DOLVisualControllerMapperController* mapper = [[DOLVisualControllerMapperController alloc] init];
  mapper.wii = self.wii;
  mapper.shakeSession = self.shakeSession;
  mapper.slot = self.slot;
  mapper.gameTitle = self.gameTitle;
  mapper.gameId = self.gameId;
  mapper.labels = self.labels;
  mapper.snapshot = self.snapshot;
  mapper.readSettings = self.readSettings;
  mapper.applySettings = self.applySettings;
  mapper.resumeGame = self.resumeGame;
  __weak DolphinSessionMenu* weakSelf = self;
  mapper.onModeChanged = ^(BOOL newWii, NSInteger newSlot) {
    weakSelf.wii = newWii;
    weakSelf.slot = newSlot;
  };
  mapper.openLegacyBinding = ^(NSDictionary* binding, BOOL wii, NSInteger slot, NSDictionary* snapshot) {
    DolphinSessionMenu* strong = weakSelf;
    if (!strong || !strong.navigationController) return;
    strong.wii = wii;
    strong.slot = slot;
    if (snapshot) strong.snapshot = snapshot;
    DolphinSessionMenu* picker = [strong child:DOLMenuDevices title:[strong text:@"chooseInput"]];
    picker.wii = wii;
    picker.slot = slot;
    if (snapshot) picker.snapshot = snapshot;
    picker.binding = binding;
    picker.returnPage = (DolphinSessionMenu*)strong.navigationController.topViewController;
    [strong.navigationController pushViewController:picker animated:YES];
  };
  [self.navigationController pushViewController:mapper animated:YES];
}

- (void)dealloc {
  [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)controllerConnectionChanged {
  DOLMenuOnMain(^{
    if (self.page == DOLMenuControls) [self reloadSettings];
  });
}

- (void)viewWillAppear:(BOOL)animated {
  [super viewWillAppear:animated];
  if (self.page == DOLMenuConsole || self.page == DOLMenuGraphics || self.page == DOLMenuHacks || self.page == DOLMenuControls)
    [self reloadSettings];
  if (self.page == DOLMenuCheats) [self reloadCheats];
  if (self.page == DOLMenuSaveStates || self.page == DOLMenuLoadStates) [self reloadStates];
  if (self.page == DOLMenuRecording) [self reloadRecording];
}

- (UINavigationBarAppearance*)modernNavigationAppearance {
  UINavigationBarAppearance* appearance = [UINavigationBarAppearance new];
  [appearance configureWithOpaqueBackground];
  appearance.backgroundColor = UIColor.systemGroupedBackgroundColor;
  appearance.shadowColor = [UIColor.separatorColor colorWithAlphaComponent:0.25];
  appearance.titleTextAttributes = @{
    NSForegroundColorAttributeName: UIColor.labelColor,
    NSFontAttributeName: [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold],
  };
  return appearance;
}

- (void)refreshRecordingStatus {
  if (self.page == DOLMenuRecording) [self reloadRecording];
}

- (void)reloadRecording {
  if (self.loading || !self.readRecording) return;
  self.loading = YES;
  self.navigationItem.rightBarButtonItem.enabled = NO;
  [self.tableView reloadData];
  __weak DolphinSessionMenu* weakSelf = self;
  self.readRecording(^(NSDictionary* data) {
    DOLMenuOnMain(^{
      DolphinSessionMenu* menu = weakSelf;
      if (!menu) return;
      menu.loading = NO;
      menu.recordingSnapshot = data;
      menu.navigationItem.rightBarButtonItem.enabled = ![data[@"busy"] boolValue];
      [menu.tableView reloadData];
      if (!data || [data[@"failed"] boolValue]) [menu showStateMessage:@"recordingFailed"];
    });
  });
}

- (void)finishRecordingOperation:(NSDictionary*)data success:(BOOL)success wasActive:(BOOL)wasActive {
  self.loading = NO;
  self.navigationController.view.userInteractionEnabled = YES;
  self.navigationItem.titleView = nil;
  if (data) self.recordingSnapshot = data;
  self.navigationItem.rightBarButtonItem.enabled = ![self.recordingSnapshot[@"busy"] boolValue];
  [self.tableView reloadData];
  if (!success) {
    [self showStateMessage:@"recordingFailed"];
    return;
  }
  // Starting returns straight to the game once native capture is confirmed.
  // Stopping stays on this page so the finished video can be shared.
  if (!wasActive && self.navigationController.topViewController == self)
    [self resumePressed];
}

- (void)operateRecording {
  if (self.loading || !self.recordingSnapshot || !self.toggleRecording ||
      !self.readRecording || [self.recordingSnapshot[@"busy"] boolValue]) return;
  BOOL wasActive = [self.recordingSnapshot[@"active"] boolValue];
  self.loading = YES;
  self.stateMessage = nil;
  self.navigationItem.prompt = nil;
  self.navigationController.view.userInteractionEnabled = NO;
  self.navigationItem.rightBarButtonItem.enabled = NO;
  UIActivityIndicatorView* activity = [[UIActivityIndicatorView alloc]
      initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
  activity.accessibilityLabel = [self text:@"recordingBusy"];
  [activity startAnimating];
  self.navigationItem.titleView = activity;
  [self.tableView reloadData];
  __weak DolphinSessionMenu* weakSelf = self;
  self.toggleRecording(^(BOOL success) {
    DOLMenuOnMain(^{
      DolphinSessionMenu* menu = weakSelf;
      if (!menu) return;
      // Keep Back, Resume and repeated taps blocked through the confirmation
      // read, not just until ReplayKit's start/stop callback arrives. Refresh
      // on failure too: an interrupted stop can still end native capture.
      menu.readRecording(^(NSDictionary* data) {
        DOLMenuOnMain(^{
          DolphinSessionMenu* current = weakSelf;
          if (!current) return;
          BOOL confirmed = success && data && ![data[@"busy"] boolValue] &&
              [data[@"active"] boolValue] != wasActive;
          [current finishRecordingOperation:data success:confirmed wasActive:wasActive];
        });
      });
    });
  });
}

- (void)reloadCheats {
  if (self.loading || !self.readCheats) return;
  self.loading = YES;
  self.navigationItem.rightBarButtonItem.enabled = NO;
  __weak DolphinSessionMenu* weakSelf = self;
  self.readCheats(^(NSDictionary* data) {
    DOLMenuOnMain(^{
      DolphinSessionMenu* menu = weakSelf;
      if (!menu) return;
      menu.loading = NO;
      menu.cheatsSnapshot = [data isKindOfClass:NSDictionary.class] ? data : @{};
      menu.navigationItem.rightBarButtonItem.enabled = YES;
      [menu.tableView reloadData];
      if (!data) [menu showStateMessage:@"settingsFailed"];
    });
  });
}

- (void)reloadStates {
  if (self.loading || !self.readStates) return;
  self.loading = YES;
  __weak DolphinSessionMenu* weakSelf = self;
  self.readStates(^(NSDictionary* data) {
    DolphinSessionMenu* menu = weakSelf;
    if (!menu) return;
    menu.loading = NO;
    menu.snapshot = data;
    [menu.tableView reloadData];
    if (!data) [menu showStateMessage:@"stateFailed"];
  });
}

- (void)showStateMessage:(NSString*)key {
  // A result belongs to this page. Avoid presenting a second alert while the
  // save/load confirmation is still dismissing or the user is navigating back.
  self.stateMessage = key;
  self.navigationItem.prompt = [self text:key];
  [self.tableView reloadData];
  if (self.view.window && self.navigationController.topViewController == self)
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, [self text:key]);
}

- (void)operateState:(NSDictionary*)slot load:(BOOL)load {
  NSInteger number = [slot[@"slot"] integerValue];
  if (self.loading || !self.performStateOperation || number < 1 || number > 10 ||
      (load && ![slot[@"loadable"] boolValue])) return;
  self.loading = YES;
  // Disable the whole navigation stack, including Back and Resume, until the
  // native disk/CPU operation completes. Lifecycle operations use the same queue.
  self.navigationController.view.userInteractionEnabled = NO;
  self.navigationItem.rightBarButtonItem.enabled = NO;
  self.stateMessage = nil;
  self.navigationItem.prompt = nil;
  UIActivityIndicatorView* activity = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
  activity.accessibilityLabel = self.title;
  [activity startAnimating];
  self.navigationItem.titleView = activity;
  __weak DolphinSessionMenu* weakSelf = self;
  self.performStateOperation([slot[@"slot"] integerValue], load, ^(BOOL success) {
    DolphinSessionMenu* menu = weakSelf;
    if (!menu) return;
    menu.loading = NO;
    menu.navigationController.view.userInteractionEnabled = YES;
    menu.navigationItem.rightBarButtonItem.enabled = YES;
    menu.navigationItem.titleView = nil;
    [menu reloadStates];
    [menu showStateMessage:success ? (load ? @"stateLoaded" : @"stateSaved") : @"stateFailed"];
  });
}

- (void)confirmState:(NSDictionary*)slot load:(BOOL)load {
  if (self.loading || self.presentedViewController || (load && ![slot[@"loadable"] boolValue])) return;
  if (!load && ![slot[@"exists"] boolValue]) { [self operateState:slot load:NO]; return; }
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:[self text:load ? @"loadState" : @"saveState"]
      message:[self text:load ? @"loadStateHelp" : @"overwriteState"] preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  __weak DolphinSessionMenu* weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:[self text:load ? @"loadState" : @"saveState"]
      style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) { [weakSelf operateState:slot load:load]; }]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (void)reloadSettings {
  if (self.loading || !self.readSettings) return;
  self.loading = YES;
  __weak DolphinSessionMenu* weakSelf = self;
  self.readSettings(self.wii, self.page == DOLMenuControls ? self.slot : -1, ^(NSDictionary* data) {
    DolphinSessionMenu* strongSelf = weakSelf;
    if (!strongSelf) return;
    strongSelf.loading = NO;
    strongSelf.snapshot = data;
    [strongSelf.tableView reloadData];
    if (!data && strongSelf.view.window) [strongSelf showFailure];
  });
}

- (void)resumePressed {
  if (self.page == DOLMenuRecording && [self.recordingSnapshot[@"busy"] boolValue]) return;
  if (!self.loading && self.resumeGame) self.resumeGame();
}

- (void)showFailure {
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:[self text:@"settingsFailed"]
      message:nil preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"close"] style:UIAlertActionStyleCancel handler:nil]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (DolphinSessionMenu*)child:(DOLMenuPage)page title:(NSString*)title {
  DolphinSessionMenu* child = [[self.class alloc] init];
  child.labels = self.labels;
  child.page = page;
  child.title = title;
  child.wii = self.wii;
  child.shakeSession = self.page == DOLMenuRoot ? self.wii : self.shakeSession;
  child.gameTitle = self.gameTitle;
  child.gameId = self.gameId;
  child.stateActionsAvailable = self.stateActionsAvailable;
  child.slot = self.slot;
  child.snapshot = self.snapshot;
  child.readSettings = self.readSettings;
  child.applySettings = self.applySettings;
  child.openDisplaySettings = self.openDisplaySettings;
  child.openShaderSettings = self.openShaderSettings;
  child.openTextureSettings = self.openTextureSettings;
  child.openTouchEditor = self.openTouchEditor;
  child.readTouchHideWithController = self.readTouchHideWithController;
  child.setTouchHideWithController = self.setTouchHideWithController;
  child.openNetPlay = self.openNetPlay;
  child.readNetPlayButtonHidden = self.readNetPlayButtonHidden;
  child.setNetPlayButtonHidden = self.setNetPlayButtonHidden;
  child.makeTranslationSettings = self.makeTranslationSettings;
  child.readTranslationSummary = self.readTranslationSummary;
  child.metalFXSpatialAvailable = self.metalFXSpatialAvailable;
  child.metalFXFrameGenAvailable = self.metalFXFrameGenAvailable;
  child.proMotion120HzAvailable = self.proMotion120HzAvailable;
  child.readStates = self.readStates;
  child.performStateOperation = self.performStateOperation;
  child.readCheats = self.readCheats;
  child.performCheatCommand = self.performCheatCommand;
  child.cheatsSnapshot = self.cheatsSnapshot;
  child.readRecording = self.readRecording;
  child.toggleRecording = self.toggleRecording;
  child.shareRecording = self.shareRecording;
  child.resumeGame = self.resumeGame;
  child.quitGame = self.quitGame;
  child.restartGame = self.restartGame;
  child.binding = self.binding;
  child.returnPage = self.returnPage;
  return child;
}

- (BOOL)isMetalFXSpatialAvailable {
  return self.metalFXSpatialAvailable ? self.metalFXSpatialAvailable.boolValue : DOLMetalFXSpatialSupported();
}

- (BOOL)isMetalFXFrameGenAvailable {
  return self.metalFXFrameGenAvailable ? self.metalFXFrameGenAvailable.boolValue : DOLMetalFXFrameGenSupported();
}

- (BOOL)isProMotion120HzAvailable {
  return self.proMotion120HzAvailable ? self.proMotion120HzAvailable.boolValue : DOLDisplaySupportsProMotion120Hz(self.view);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView*)tableView {
  if (self.page == DOLMenuGraphics) return self.snapshot ? 2 : 1;
  if (self.page != DOLMenuControls) return 1;
  return [self bindingsSection] + 1;
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  switch (self.page) {
    case DOLMenuRoot: return self.rootKeys.count;
    case DOLMenuRecording: return 2;
    case DOLMenuTouchControls: return 2;
    case DOLMenuNetPlay: return 2;
    case DOLMenuSaveStates:
    case DOLMenuLoadStates: return [self.snapshot[@"slots"] count];
    case DOLMenuConsole: return self.snapshot ? 2 : 0;
    case DOLMenuGraphics:
      if (!self.snapshot) return 0;
      if (section == 1) return 2;
      return 4 + (self.openDisplaySettings?1:0) + (self.openShaderSettings?1:0) + (self.openTextureSettings?1:0);
    case DOLMenuHacks: return self.snapshot ? 8 : 0;
    case DOLMenuCheats:
      return self.cheatsSnapshot ? 5 +
          [self.cheatsSnapshot[@"gecko"] count] +
          [self.cheatsSnapshot[@"actionReplay"] count] : 0;
    case DOLMenuControls:
      // Wii: controller type, player, physical controller, extension, phone
      // shake on/off, phone shake sensitivity (Build 442), controller profile.
      // GameCube page during a Wii session also shows the controller profile row.
      if (section == 0) return self.wii ? 7 : (self.shakeSession ? 4 : 3);
      if ([self isShakeAssignmentSection:section]) return 1;
      return [self.snapshot[@"controls"] count];
    case DOLMenuDevices: return [self.snapshot[@"devices"] count] + 1;
    default: return self.choices.count;
  }
}

- (NSString*)tableView:(UITableView*)tableView titleForHeaderInSection:(NSInteger)section {
  if (self.page == DOLMenuGraphics && section == 1) return DOLMetalFXText(@"section", self.labels[@"__locale"]);
  if (self.page == DOLMenuControls && section == [self bindingsSection]) return [self text:@"bindings"];
  return nil;
}

- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
  if (self.page == DOLMenuGraphics) {
    return section == 1 ? DOLMetalFXText(@"help", self.labels[@"__locale"]) : [self text:@"graphicsHelp"];
  }
  if (self.page == DOLMenuHacks) return [self text:@"hacksHelp"];
  if (self.page == DOLMenuCheats) {
    NSString* help=[NSString stringWithFormat:@"%@\n%@",NeoCheatText(@"helpExact",self.labels[@"__locale"]),NeoCheatText(@"helpDelete",self.labels[@"__locale"])];
    if(self.stateMessage.length) help=[NSString stringWithFormat:@"%@\n\n%@",self.stateMessage,help];
    if (self.cheatsSnapshot && ![self.cheatsSnapshot[@"gecko"] count] &&
        ![self.cheatsSnapshot[@"actionReplay"] count]) {
      return [NSString stringWithFormat:@"%@\n%@ · r%@\n\n%@",
          [self text:@"noCheatsAvailable"], self.cheatsSnapshot[@"gameId"] ?: @"",
          self.cheatsSnapshot[@"revision"] ?: @0, help];
    }
    return help;
  }
  if (self.page == DOLMenuRecording) {
    NSString* help = [self text:@"recordingHelp"];
    return self.stateMessage ? [NSString stringWithFormat:@"%@\n\n%@",
        [self text:self.stateMessage], help] : help;
  }
  if (self.page == DOLMenuSaveStates || self.page == DOLMenuLoadStates) {
    NSString* help = [self text:@"savestatesHelp"];
    return self.stateMessage ? [NSString stringWithFormat:@"%@\n\n%@", [self text:self.stateMessage], help] : help;
  }
  if (self.page == DOLMenuConsole) return [self text:@"languageHelp"];
  if (self.page == DOLMenuTouchControls)
    return [NSString stringWithFormat:@"%@\n\n%@", self.labels[@"touch.hideWithControllerHelp"] ?: @"",
        self.labels[@"touch.dolphinPlayerOneNote"] ?: @""];
  if (self.page == DOLMenuNetPlay)
    return self.labels[@"netplay.menuHelp"] ?: @"Browse live public Netplay parties, create a room, or hide the floating multiplayer button while keeping Netplay accessible here.";
  if (self.page == DOLMenuControls && section == 0 && self.wii)
    return [NSString stringWithFormat:@"%@\n\n%@", DOLPhoneShakeText(@"help",self.labels[@"__locale"]),
            [self text:@"shakeSensitivityHelp"]];
  if (self.page == DOLMenuControls && [self isShakeAssignmentSection:section])
    return [self text:@"shakeAssignHelp"];
  if (self.page == DOLMenuControls && section == [self bindingsSection]) return [self text:@"bindingsHelp"];
  return nil;
}

- (void)tableView:(UITableView*)tableView willDisplayFooterView:(UIView*)view forSection:(NSInteger)section {
  if([view isKindOfClass:UITableViewHeaderFooterView.class]) {
    UITableViewHeaderFooterView* footer=(UITableViewHeaderFooterView*)view;
    footer.contentView.backgroundColor=UIColor.systemGroupedBackgroundColor;
    footer.textLabel.textColor=UIColor.labelColor;
    footer.textLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    footer.textLabel.adjustsFontForContentSizeCategory=YES;
    footer.textLabel.numberOfLines=0;
  }
}

- (NSString*)graphicsValue:(NSString*)key {
  NSNumber* raw = self.snapshot[@"graphics"][key];
  NSInteger value = raw.integerValue;
  if ([key isEqual:@"resolution"]) return value == 0 ? [self text:@"auto"] : [NSString stringWithFormat:@"%ld×", (long)value];
  if ([key isEqual:@"vsync"]) return [self text:value ? @"on" : @"off"];
  if ([key isEqual:@"anisotropy"]) return value < 0 ? [self text:@"auto"] : [NSString stringWithFormat:@"%ld×", 1L << MIN(value, 4)];
  NSArray* aspects = @[[self text:@"auto"], @"16:9", @"4:3", [self text:@"stretch"]];
  return value >= 0 && value < aspects.count ? aspects[value] : [self text:@"custom"];
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
  UITableViewCell* cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
  cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
  cell.tintColor = UIColor.systemIndigoColor;
  cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
  cell.textLabel.textColor = UIColor.labelColor;
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  cell.textLabel.numberOfLines = 0;
  cell.detailTextLabel.numberOfLines = 0;
  cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
  NSInteger row = indexPath.row;
  if (self.page == DOLMenuRoot) {
    NSString* key = self.rootKeys[row];
    cell.textLabel.text = [self text:key];
    NSDictionary<NSString*, NSString*>* symbols = @{
      @"graphics": @"display",
      @"hacks": @"wrench.and.screwdriver",
      @"cheats": @"bolt.shield",
      @"controls": @"gamecontroller",
      @"touchControls": @"hand.tap",
      @"console": @"gearshape.2",
      @"translation": @"translate",
      @"saveState": @"square.and.arrow.down",
      @"loadState": @"square.and.arrow.up",
      @"recording": @"record.circle",
      @"resume": @"play.fill",
      @"quit": @"xmark.circle",
    };
    cell.imageView.image = [key isEqual:@"netplay"]
        ? DOLNetPlayIconImage(CGSizeMake(24, 24))
        : [UIImage systemImageNamed:symbols[key] ?: @"circle"];
    cell.imageView.tintColor = [key isEqual:@"quit"] ? UIColor.systemRedColor
        : ([key isEqual:@"netplay"] ? UIColor.systemTealColor : UIColor.systemIndigoColor);
    if ([key isEqual:@"quit"]) cell.textLabel.textColor = UIColor.systemRedColor;
    if ([key isEqual:@"netplay"] && self.readNetPlayButtonHidden && self.readNetPlayButtonHidden()) {
      cell.detailTextLabel.text = self.labels[@"netplay.hudButtonHiddenShort"] ?: @"Button hidden";
    }
    if ([key isEqual:@"touchControls"]) {
      cell.detailTextLabel.text = self.labels[@"touch.touchControlsDetail"];
      cell.accessibilityIdentifier = @"dolphin.menu.touchControls";
    }
    if ([key isEqual:@"translation"]) {
      cell.detailTextLabel.text = self.readTranslationSummary ? self.readTranslationSummary() : nil;
      cell.accessibilityIdentifier = @"dolphin.menu.autoTranslation";
    }
  } else if (self.page == DOLMenuNetPlay) {
    if (row == 0) {
      cell.textLabel.text = self.labels[@"netplay.openSheet"] ?: @"Open Netplay";
      cell.detailTextLabel.text = self.labels[@"netplay.openSheetDetail"] ?: @"Live parties, join or host a room";
      cell.imageView.image = DOLNetPlayIconImage(CGSizeMake(24, 24));
      cell.imageView.tintColor = UIColor.systemTealColor;
      cell.accessibilityIdentifier = @"dolphin.menu.openNetPlay";
    } else {
      const BOOL hidden = self.readNetPlayButtonHidden ? self.readNetPlayButtonHidden() : NO;
      cell.textLabel.text = self.labels[@"netplay.hudButtonToggle"] ?: @"In-game Netplay button";
      cell.detailTextLabel.text = hidden
          ? (self.labels[@"netplay.hudButtonHiddenShort"] ?: @"Hidden")
          : (self.labels[@"netplay.hudButtonShownShort"] ?: @"Visible");
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.accessibilityIdentifier = @"dolphin.menu.toggleNetPlayButton";
    }
  } else if (self.page == DOLMenuTouchControls) {
    if (row == 0) {
      cell.textLabel.text = self.labels[@"touch.editTouchControls"] ?: @"Edit touch controls";
      cell.detailTextLabel.text = self.labels[@"touch.editTouchControlsDetail"];
      cell.imageView.image = [UIImage systemImageNamed:@"slider.horizontal.3"];
      cell.accessibilityIdentifier = @"dolphin.menu.editTouchControls";
    } else {
      const BOOL hide = self.readTouchHideWithController ? self.readTouchHideWithController() : YES;
      cell.textLabel.text = self.labels[@"touch.hideWithController"] ?: @"Hide touch controls when a controller is connected";
      cell.detailTextLabel.text = [self text:hide ? @"on" : @"off"];
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.accessibilityIdentifier = @"dolphin.menu.hideTouchWithController";
    }
  } else if (self.page == DOLMenuCheats) {
    NSArray* gecko = [self.cheatsSnapshot[@"gecko"] isKindOfClass:NSArray.class]
        ? self.cheatsSnapshot[@"gecko"] : @[];
    NSArray* actionReplay = [self.cheatsSnapshot[@"actionReplay"] isKindOfClass:NSArray.class]
        ? self.cheatsSnapshot[@"actionReplay"] : @[];
    if (row == 0) {
      cell.textLabel.text = [self text:@"enableCheats"];
      cell.detailTextLabel.text = [self text:
          [self.cheatsSnapshot[@"masterEnabled"] boolValue] ? @"on" : @"off"];
    } else if (row == 1) {
      cell.textLabel.text = [self text:@"downloadGecko"];
      cell.detailTextLabel.text = @"RewindBox · Gecko · Action Replay";
      cell.accessibilityIdentifier = @"unifiedCheatCatalogue";
    } else if (row == 2) {
      cell.textLabel.text = NeoCheatText(@"addCheat",self.labels[@"__locale"]);
      cell.detailTextLabel.text = @"Gecko · Action Replay · INI";
    } else if (row == 3) {
      cell.textLabel.text = NeoCheatText(@"searchOther",self.labels[@"__locale"]);
      cell.detailTextLabel.text = [NSString stringWithFormat:@"Dolphin Wiki · %@ · r%@",self.cheatsSnapshot[@"gameId"]?:@"",self.cheatsSnapshot[@"revision"]?:@0];
    } else if (row == 4) {
      cell.textLabel.text=NeoCheatText(@"importFile",self.labels[@"__locale"]);
      cell.detailTextLabel.text=@"TXT · INI · GCT";
      cell.accessibilityIdentifier=@"cheatImportRow";
    } else {
      NSInteger offset = row - 5;
      NSDictionary* item = nil;
      NSString* typeLabel = nil;
      if (offset < (NSInteger)gecko.count) {
        item = gecko[offset];
        typeLabel = [self text:@"geckoCodes"];
      } else {
        offset -= gecko.count;
        if (offset < (NSInteger)actionReplay.count) {
          item = actionReplay[offset];
          typeLabel = [self text:@"actionReplayCodes"];
        }
      }
      cell.textLabel.text = NeoCheatDisplayName(NeoField(item,@"name"));
      NSString* creator = [item[@"creator"] isKindOfClass:NSString.class] ? item[@"creator"] : @"";
      const BOOL blocked = [self.cheatsSnapshot[@"hardcore"] boolValue] &&
          ![item[@"approved"] boolValue] && ![item[@"enabled"] boolValue];
      NSString* detail = creator.length
          ? [NSString stringWithFormat:@"%@ · %@", typeLabel ?: @"", creator]
          : typeLabel;
      cell.detailTextLabel.text = blocked
          ? [NSString stringWithFormat:@"%@ · %@", detail ?: @"", [self text:@"hardcoreCheatBlocked"]]
          : detail;
      cell.accessoryType = [item[@"enabled"] boolValue]
          ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
      if (blocked) {
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.userInteractionEnabled = NO;
        cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
      }
    }
  } else if (self.page == DOLMenuRecording) {
    BOOL busy = self.loading || [self.recordingSnapshot[@"busy"] boolValue];
    BOOL hasVideo = [self.recordingSnapshot[@"hasVideo"] boolValue];
    BOOL enabled = !busy && self.recordingSnapshot &&
        (row == 0 ? self.toggleRecording != nil : hasVideo && self.shareRecording != nil &&
            ![self.recordingSnapshot[@"active"] boolValue]);
    cell.textLabel.text = [self text:row == 0
        ? ([self.recordingSnapshot[@"active"] boolValue] ? @"stopRecording" : @"startRecording")
        : @"shareRecording"];
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (busy) cell.detailTextLabel.text = [self text:@"recordingBusy"];
    else if (row == 1 && !hasVideo) cell.detailTextLabel.text = [self text:@"recordingNoVideo"];
    if (!enabled) {
      cell.textLabel.textColor = UIColor.secondaryLabelColor;
      cell.selectionStyle = UITableViewCellSelectionStyleNone;
      cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
    }
  } else if (self.page == DOLMenuSaveStates || self.page == DOLMenuLoadStates) {
    NSDictionary* slot = self.snapshot[@"slots"][row];
    NSString* number = [[self text:@"stateSlot"] stringByReplacingOccurrencesOfString:@"{slot}" withString:[slot[@"slot"] stringValue]];
    cell.textLabel.text = self.gameTitle.length ? [NSString stringWithFormat:@"%@ — %@", self.gameTitle, number] : number;
    if ([slot[@"exists"] boolValue]) {
      NSDate* date = [NSDate dateWithTimeIntervalSince1970:[slot[@"modified"] doubleValue]];
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", slot[@"filename"],
          [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle]];
    } else cell.detailTextLabel.text = [self text:@"stateEmpty"];
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (self.page == DOLMenuLoadStates && ![slot[@"loadable"] boolValue]) {
      cell.textLabel.textColor = UIColor.secondaryLabelColor;
      cell.selectionStyle = UITableViewCellSelectionStyleNone;
      cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
      if ([slot[@"exists"] boolValue])
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", slot[@"filename"], [self text:@"stateFailed"]];
    }
  } else if (self.page == DOLMenuConsole) {
    cell.textLabel.text = [self text:row == 0 ? @"consoleLanguage" : @"restart"];
    if (row == 0) {
      for (NSDictionary* language in self.snapshot[@"console"][@"languages"])
        if ([language[@"selected"] boolValue]) cell.detailTextLabel.text = language[@"name"];
    } else if ([self.snapshot[@"console"][@"restartNeeded"] boolValue]) {
      cell.detailTextLabel.text = [self text:@"restartRequired"];
    }
  } else if (self.page == DOLMenuGraphics) {
    if (indexPath.section == 1) {
      NSString* locale = self.labels[@"__locale"] ?: @"en";
      const BOOL isFrameGen = (row == 1);
      NSString* key = isFrameGen ? @"metalFxFrameGen" : @"metalFxUpscaling";
      const BOOL supported = isFrameGen ? [self isMetalFXFrameGenAvailable] : [self isMetalFXSpatialAvailable];
      NSDictionary* gfx = [self.snapshot[@"graphics"] isKindOfClass:NSDictionary.class] ? self.snapshot[@"graphics"] : nil;
      const BOOL enabled = supported && [gfx[key] boolValue];
      cell.textLabel.text = DOLMetalFXText(isFrameGen ? @"frameGenTitle" : @"spatialTitle", locale);
      cell.accessibilityIdentifier = isFrameGen ? @"dolphin.graphics.metalFxFrameGen" : @"dolphin.graphics.metalFxSpatial";
      if (supported) {
        NSString* onLabel = self.labels[@"on"] ?: DOLPacingText(@"on", locale);
        NSString* offLabel = self.labels[@"off"] ?: DOLPacingText(@"off", locale);
        NSString* stateText = (isFrameGen && enabled && [self isProMotion120HzAvailable])
            ? DOLMetalFXText(@"frameGenOn120Hz", locale)
            : (enabled ? onLabel : offLabel);
        NSString* descText = DOLMetalFXText(isFrameGen ? @"frameGenDetail" : @"spatialDetail", locale);
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", stateText, descText];
      } else {
        NSString* reasonKey = (isFrameGen && self.metalFXFrameGenAvailable == nil && DOLMetalFXFrameGenRequiresNewerOS())
            ? @"requiresIOS26" : @"unavailable";
        cell.detailTextLabel.text = DOLMetalFXText(reasonKey, locale);
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
      }
      return cell;
    }
    if(row==4+(self.openDisplaySettings?1:0)+(self.openShaderSettings?1:0) && self.openTextureSettings){
      cell.textLabel.text=DOLTextureText(@"title",self.labels[@"__locale"]?:@"en");
      cell.detailTextLabel.text=@"PNG · DDS";cell.accessibilityIdentifier=@"dolphinHDTexturesFromMenu";return cell;
    }
    if(row==4 && self.openDisplaySettings){
      cell.textLabel.text=DOLPacingText(@"title",self.labels[@"__locale"]?:@"en");
      cell.detailTextLabel.text=@"60 / 120 Hz · Metal";
      return cell;
    }
    if(row==4+(self.openDisplaySettings?1:0) && self.openShaderSettings){
      NSString* locale=self.labels[@"__locale"]?:@"en";
      cell.textLabel.text=DOLShaderText(@"title",locale);
      cell.detailTextLabel.text=DOLShaderText(@"nextLaunch",locale);
      cell.accessibilityIdentifier=@"dolphinPostProcessingFromMenu";
      return cell;
    }
    NSString* key = @[@"resolution", @"aspect", @"anisotropy", @"vsync"][row];
    cell.textLabel.text = [self text:key];
    cell.detailTextLabel.text = [self graphicsValue:key];
  } else if (self.page == DOLMenuHacks) {
    NSString* key = @[@"viSkip", @"skipEfbAccess", @"ignoreFormatChanges",
        @"efbCopyToTexture", @"deferEfbCopies", @"fastDepth",
        @"disableBoundingBox", @"vertexRounding"][row];
    cell.textLabel.text = [self text:key];
    cell.detailTextLabel.text = [self text:[self.snapshot[@"hacks"][key] boolValue] ? @"on" : @"off"];
  } else if (self.page == DOLMenuControls) {
    if (indexPath.section == 0 && self.wii && row == 4) {
      cell.textLabel.text=DOLPhoneShakeText(@"title",self.labels[@"__locale"]);
      const NSInteger status = [TCManagerInterface phoneShakeRoutingStatus];
      const BOOL enabled = DOLPhoneShakeEnabled();
      const BOOL failed = enabled && (status == 2 || status == 3);
      cell.detailTextLabel.text = failed ? DOLPhoneShakeText(status == 2 ? @"routeFailed" : @"sensorUnavailable", self.labels[@"__locale"])
          : DOLPacingText(enabled ? @"on" : @"off", self.labels[@"__locale"]);
      cell.accessoryType = enabled && !failed ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
      return cell;
    }
    if (indexPath.section == 0 && self.wii && row == 5) {
      // Phone shake sensitivity (Build 442): a local preference read by the
      // Swift detector, never a core request. Tapping cycles the three levels.
      cell.textLabel.text = [self text:@"shakeSensitivity"];
      cell.detailTextLabel.text = [self text:DOLPhoneShakeSensitivityLabelKey(DOLPhoneShakeSensitivity())];
      cell.accessibilityIdentifier = @"dolphinPhoneShakeSensitivity";
      cell.accessoryType = UITableViewCellAccessoryNone;
      return cell;
    }
    if (indexPath.section == 0 &&
        ((self.wii && row == 6) || (!self.wii && self.shakeSession && row == 3))) {
      NSString* locale = self.labels[@"__locale"];
      const auto active = DOLDetectControllerProfileFromSnapshot(self.snapshot, self.slot);
      NSString* detailKey = active == DolphinControllerProfiles::ProfileId::MarioKartWii
          ? @"mkwiiTitle"
          : (active == DolphinControllerProfiles::ProfileId::StandardPhysical ? @"standardTitle" : @"custom");
      cell.textLabel.text = DOLControllerProfileText(@"row", locale);
      cell.detailTextLabel.text = DOLControllerProfileText(detailKey, locale);
      cell.imageView.image = [UIImage systemImageNamed:@"gamecontroller.fill"];
      cell.imageView.tintColor = UIColor.systemIndigoColor;
      cell.accessibilityIdentifier = @"dolphinControllerProfile";
      return cell;
    }
    if ([self isShakeAssignmentSection:indexPath.section]) {
      // One controller button for Shake X, Y and Z (player 1 keeps touch/phone).
      cell.textLabel.text = [self text:@"shakeAssign"];
      cell.detailTextLabel.text = [self shakeAssignmentDetail];
      cell.imageView.image = [UIImage systemImageNamed:@"hand.wave"];
      cell.imageView.tintColor = UIColor.systemIndigoColor;
      cell.accessibilityIdentifier = @"dolphinShakeAssignment";
      return cell;
    }
    if (indexPath.section == 0) {
      cell.textLabel.text = [self text:(self.wii ? @[@"controllerType", @"player", @"physicalController", @"extension"] : @[@"controllerType", @"player", @"physicalController"])[row]];
      if (row == 0) cell.detailTextLabel.text = self.wii ? [self text:@"wiimote"] : @"GameCube";
      if (row == 1) cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld", (long)self.slot + 1];
      if (row == 2) cell.detailTextLabel.text = self.snapshot[@"device"];
      if (row == 3) {
        for (NSDictionary* item in self.snapshot[@"extensions"])
          if ([item[@"selected"] boolValue]) cell.detailTextLabel.text = [self controlLabel:item[@"name"]];
      }
    } else {
      NSDictionary* binding = self.snapshot[@"controls"][row];
      cell.textLabel.text = [NSString stringWithFormat:@"%@ — %@", [self controlLabel:binding[@"group"]], [self controlLabel:binding[@"name"]]];
      NSString* expression = binding[@"expression"];
      cell.detailTextLabel.text = expression.length ? expression : [self text:@"unassigned"];
    }
  } else if (self.page == DOLMenuDevices) {
    cell.textLabel.text = row == 0 ? [self text:@"clearBinding"] : self.snapshot[@"devices"][row - 1][@"name"];
  } else {
    NSDictionary* choice = self.choices[row];
    cell.textLabel.text = choice[@"title"] ?: choice[@"name"];
    if ([choice[@"subtitle"] isKindOfClass:NSString.class])
      cell.detailTextLabel.text = choice[@"subtitle"];
    if ([choice[@"selected"] boolValue]) cell.accessoryType = UITableViewCellAccessoryCheckmark;
    if ([choice[@"disabled"] boolValue]) {
      cell.textLabel.textColor = UIColor.secondaryLabelColor;
      cell.selectionStyle = UITableViewCellSelectionStyleNone;
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
    }
  }
  return cell;
}

- (void)apply:(NSDictionary*)request thenReturn:(BOOL)returnToBindings {
  if (self.loading || !self.applySettings) return;
  if (!DOLSerializeMenuRequest(request)) { [self showFailure]; return; }
  self.loading = YES;
  self.view.userInteractionEnabled = NO;
  self.navigationItem.rightBarButtonItem.enabled = NO;
  __weak DolphinSessionMenu* weakSelf = self;
  self.applySettings(request, ^(BOOL success) {
    DolphinSessionMenu* strongSelf = weakSelf;
    if (!strongSelf) return;
    strongSelf.loading = NO;
    strongSelf.view.userInteractionEnabled = YES;
    strongSelf.navigationItem.rightBarButtonItem.enabled = YES;
    if (!success) { [strongSelf showFailure]; return; }
    if (returnToBindings && strongSelf.returnPage)
      [strongSelf.navigationController popToViewController:strongSelf.returnPage animated:YES];
    else
      [strongSelf.navigationController popViewControllerAnimated:YES];
  });
}

- (NSDictionary*)bindingRequest:(NSString*)expression {
  if ([self.binding[@"id"] isEqual:DOLShakeAssignmentControlId()]) {
    // The bridge writes the three axes itself; this id never reaches the donor.
    if (![expression isKindOfClass:NSString.class]) return nil;
    return @{@"kind": DOLShakeAssignmentKind(), @"expression": expression,
             @"wii": @(self.wii), @"slot": @(self.slot)};
  }
  return @{@"kind": @"binding", @"id": self.binding[@"id"], @"expression": expression,
           @"wii": @(self.wii), @"slot": @(self.slot)};
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  if (self.loading) return;
  NSInteger row = indexPath.row;
  if (indexPath.section < 0 || indexPath.section >= [self numberOfSectionsInTableView:tableView] ||
      row < 0 || row >= [self tableView:tableView numberOfRowsInSection:indexPath.section]) return;
  if (self.page == DOLMenuRoot) {
    NSString* key = self.rootKeys[row];
    if ([key isEqual:@"resume"]) { [self resumePressed]; return; }
    if ([key isEqual:@"quit"]) {
      UIAlertController* alert = [UIAlertController alertControllerWithTitle:[self text:@"quit"]
          message:[self text:@"quitHelp"] preferredStyle:UIAlertControllerStyleAlert];
      [alert addAction:[UIAlertAction actionWithTitle:[self text:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
      __weak DolphinSessionMenu* weakSelf = self;
      [alert addAction:[UIAlertAction actionWithTitle:[self text:@"quit"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) {
        if (weakSelf.quitGame) weakSelf.quitGame();
      }]];
      [self presentViewController:alert animated:YES completion:nil];
      return;
    }
    if([key isEqual:@"cheats"]){[self.navigationController pushViewController:[self directCheats] animated:YES];return;}
    if ([key isEqual:@"touchControls"]) {
      [self.navigationController pushViewController:[self child:DOLMenuTouchControls title:[self text:key]] animated:YES];
      return;
    }
    if ([key isEqual:@"netplay"]) {
      [self.navigationController pushViewController:[self child:DOLMenuNetPlay title:[self text:key]] animated:YES];
      return;
    }
    if ([key isEqual:@"translation"]) {
      UIViewController* vc = self.makeTranslationSettings ? self.makeTranslationSettings() : nil;
      if (vc) [self.navigationController pushViewController:vc animated:YES];
      return;
    }
    DOLMenuPage page = [key isEqual:@"graphics"] ? DOLMenuGraphics :
        [key isEqual:@"hacks"] ? DOLMenuHacks :
        [key isEqual:@"cheats"] ? DOLMenuCheats :
        [key isEqual:@"controls"] ? DOLMenuControls :
        [key isEqual:@"console"] ? DOLMenuConsole :
        [key isEqual:@"saveState"] ? DOLMenuSaveStates :
        [key isEqual:@"loadState"] ? DOLMenuLoadStates : DOLMenuRecording;
    [self.navigationController pushViewController:[self child:page
        title:[self text:key]] animated:YES];
  } else if (self.page == DOLMenuNetPlay) {
    if (row == 0) {
      if (self.openNetPlay) self.openNetPlay();
    } else if (self.setNetPlayButtonHidden) {
      const BOOL hidden = self.readNetPlayButtonHidden ? self.readNetPlayButtonHidden() : NO;
      self.setNetPlayButtonHidden(!hidden);
      [tableView reloadData];
    }
  } else if (self.page == DOLMenuTouchControls) {
    if (row == 0) {
      if (self.openTouchEditor) self.openTouchEditor();
    } else if (self.setTouchHideWithController) {
      const BOOL hide = self.readTouchHideWithController ? self.readTouchHideWithController() : YES;
      self.setTouchHideWithController(!hide);
      [tableView reloadData];
    }
  } else if (self.page == DOLMenuCheats) {
    if (!self.performCheatCommand || !self.cheatsSnapshot) return;
    if (row == 1) {[self openUnifiedCheatCatalogue];return;}
    if (row == 2) {[self openManualCheatEditor:NO];return;}
    if (row == 4) {[self openManualCheatEditor:YES];return;}
    if (row == 3) {
      NSString* id=NeoField(self.cheatsSnapshot,@"gameId");
      NSString* query=[id stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
      NSURL* url=[NSURL URLWithString:[@"https://wiki.dolphin-emu.org/index.php?title=Special%3ASearch&search=" stringByAppendingString:query?:@""]];
      [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];return;
    }
    NSArray* gecko = [self.cheatsSnapshot[@"gecko"] isKindOfClass:NSArray.class]
        ? self.cheatsSnapshot[@"gecko"] : @[];
    NSArray* actionReplay = [self.cheatsSnapshot[@"actionReplay"] isKindOfClass:NSArray.class]
        ? self.cheatsSnapshot[@"actionReplay"] : @[];
    NSMutableDictionary* request = [NSMutableDictionary dictionary];
    if (row == 0) {
      request[@"kind"] = @"master";
      request[@"enabled"] = @(![self.cheatsSnapshot[@"masterEnabled"] boolValue]);
    } else if (row == 1) {
      NSString* gameTdbId = [self.cheatsSnapshot[@"gameTdbId"] isKindOfClass:NSString.class]
          ? self.cheatsSnapshot[@"gameTdbId"] : @"";
      if (!gameTdbId.length) return;
      request[@"kind"] = @"download";
    } else {
      NSInteger offset = row - 5;
      NSDictionary* item = nil;
      if (offset < (NSInteger)gecko.count) item = gecko[offset];
      else {
        offset -= gecko.count;
        if (offset < (NSInteger)actionReplay.count) item = actionReplay[offset];
      }
      if (!item) return;
      request[@"kind"] = @"toggle";
      request[@"type"] = item[@"type"] ?: @"";
      request[@"index"] = item[@"index"] ?: @(-1);
      request[@"enabled"] = @(![item[@"enabled"] boolValue]);
    }
    self.loading = YES;
    self.navigationController.view.userInteractionEnabled = NO;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    __weak DolphinSessionMenu* weakSelf = self;
    self.performCheatCommand(request, ^(BOOL success, NSDictionary* result) {
      DOLMenuOnMain(^{
        DolphinSessionMenu* menu = weakSelf;
        if (!menu) return;
        menu.loading = NO;
        menu.navigationController.view.userInteractionEnabled = YES;
        menu.navigationItem.rightBarButtonItem.enabled = YES;
        if ([request[@"kind"] isEqual:@"download"]) {
          if (success && [result[@"downloaded"] integerValue] == 0) {
            menu.stateMessage = [menu text:@"noCheatsAvailable"];
          } else if (success) {
            NSInteger added = [result[@"added"] integerValue];
            menu.stateMessage = [[menu text:@"downloadedCodes"]
                stringByReplacingOccurrencesOfString:@"{count}"
                withString:[NSString stringWithFormat:@"%ld",(long)added]];
            if([result[@"sources"] containsObject:@"https://www.gc-forever.com/forums/viewtopic.php?t=2145"]) menu.stateMessage=[menu.stateMessage stringByAppendingFormat:@"\nRalf · gc-forever. %@",NeoCheatText(@"catalogueScope",menu.labels[@"__locale"])];
          } else menu.stateMessage = NeoCheatText(NeoField(result,@"errorKey").length?result[@"errorKey"]:@"networkError",menu.labels[@"__locale"]);
        } else menu.stateMessage = success ? [menu text:@"cheatUpdated"] : [menu text:@"settingsFailed"];
        menu.navigationItem.prompt = menu.stateMessage;
        [menu reloadCheats];
      });
    });
  } else if (self.page == DOLMenuRecording) {
    if ([self.recordingSnapshot[@"busy"] boolValue]) return;
    if (row == 0) [self operateRecording];
    else if (row == 1 && ![self.recordingSnapshot[@"active"] boolValue] &&
             [self.recordingSnapshot[@"hasVideo"] boolValue] && self.shareRecording)
      self.shareRecording();
  } else if (self.page == DOLMenuSaveStates || self.page == DOLMenuLoadStates) {
    NSDictionary* slot = self.snapshot[@"slots"][row];
    BOOL load = self.page == DOLMenuLoadStates;
    if (load && ![slot[@"loadable"] boolValue]) return;
    [self confirmState:slot load:load];
  } else if (self.page == DOLMenuConsole) {
    if (row == 1) { [self confirmRestart]; return; }
    DolphinSessionMenu* child = [self child:DOLMenuChoices title:[self text:@"consoleLanguage"]];
    NSMutableArray* choices = [NSMutableArray array];
    for (NSDictionary* language in self.snapshot[@"console"][@"languages"])
      [choices addObject:@{@"title": language[@"name"], @"selected": language[@"selected"],
        @"request": @{@"kind": @"language", @"wii": @(self.wii), @"value": language[@"value"]}}];
    child.choices = choices;
    [self.navigationController pushViewController:child animated:YES];
  } else if (self.page == DOLMenuGraphics) {
    if (indexPath.section == 1) {
      NSString* locale = self.labels[@"__locale"] ?: @"en";
      const BOOL isFrameGen = (row == 1);
      const BOOL supported = isFrameGen ? [self isMetalFXFrameGenAvailable] : [self isMetalFXSpatialAvailable];
      if (!supported) return;
      NSString* key = isFrameGen ? @"metalFxFrameGen" : @"metalFxUpscaling";
      NSDictionary* gfx = [self.snapshot[@"graphics"] isKindOfClass:NSDictionary.class] ? self.snapshot[@"graphics"] : nil;
      const BOOL enabled = [gfx[key] boolValue];
      NSString* onLabel = (isFrameGen && [self isProMotion120HzAvailable])
          ? DOLMetalFXText(@"frameGenOn120Hz", locale)
          : (self.labels[@"on"] ?: DOLPacingText(@"on", locale));
      NSString* offLabel = self.labels[@"off"] ?: DOLPacingText(@"off", locale);
      DolphinSessionMenu* child = [self child:DOLMenuChoices title:DOLMetalFXText(isFrameGen ? @"frameGenTitle" : @"spatialTitle", locale)];
      child.choices = @[
        @{@"title": offLabel, @"selected": @(!enabled),
          @"request": @{@"kind": @"graphics", @"key": key, @"value": @0}},
        @{@"title": onLabel, @"selected": @(enabled),
          @"request": @{@"kind": @"graphics", @"key": key, @"value": @1}},
      ];
      [self.navigationController pushViewController:child animated:YES];
      return;
    }
    if(row==4+(self.openDisplaySettings?1:0)+(self.openShaderSettings?1:0) && self.openTextureSettings){self.openTextureSettings();return;}
    if(row==4 && self.openDisplaySettings){self.openDisplaySettings();return;}
    if(row==4+(self.openDisplaySettings?1:0) && self.openShaderSettings){self.openShaderSettings();return;}
    NSString* key = @[@"resolution", @"aspect", @"anisotropy", @"vsync"][row];
    NSArray* values;
    NSArray* titles;
    if (row == 0) { values = @[@1, @2, @3, @4]; titles = @[@"1×", @"2×", @"3×", @"4×"]; }
    else if (row == 1) { values = @[@0, @1, @2, @3]; titles = @[[self text:@"auto"], @"16:9", @"4:3", [self text:@"stretch"]]; }
    else if (row == 2) { values = @[@(-1), @0, @1, @2, @3, @4]; titles = @[[self text:@"auto"], @"1×", @"2×", @"4×", @"8×", @"16×"]; }
    else { values = @[@0, @1]; titles = @[[self text:@"off"], [self text:@"on"]]; }
    NSMutableArray* choices = [NSMutableArray array];
    for (NSUInteger index = 0; index < values.count; index++)
      [choices addObject:@{@"title": titles[index], @"selected": @([self.snapshot[@"graphics"][key] isEqual:values[index]]),
        @"request": @{@"kind": @"graphics", @"key": key, @"value": values[index]}}];
    DolphinSessionMenu* child = [self child:DOLMenuChoices title:[self text:key]];
    child.choices = choices;
    [self.navigationController pushViewController:child animated:YES];
  } else if (self.page == DOLMenuHacks) {
    NSString* key = @[@"viSkip", @"skipEfbAccess", @"ignoreFormatChanges",
        @"efbCopyToTexture", @"deferEfbCopies", @"fastDepth",
        @"disableBoundingBox", @"vertexRounding"][row];
    const BOOL enabled = [self.snapshot[@"hacks"][key] boolValue];
    DolphinSessionMenu* child = [self child:DOLMenuChoices title:[self text:key]];
    child.choices = @[
      @{@"title": [self text:@"off"], @"selected": @(!enabled),
        @"request": @{@"kind": @"hack", @"key": key, @"value": @NO}},
      @{@"title": [self text:@"on"], @"selected": @(enabled),
        @"request": @{@"kind": @"hack", @"key": key, @"value": @YES}},
    ];
    [self.navigationController pushViewController:child animated:YES];
  } else if (self.page == DOLMenuControls) {
  if (self.wii && indexPath.section == 0 && row == 4) {
    [NSUserDefaults.standardUserDefaults setBool:!DOLPhoneShakeEnabled() forKey:DOLPhoneShakeKey];
    [NSNotificationCenter.defaultCenter postNotificationName:@"NeoStation.Dolphin.PhoneShakeChanged" object:nil];
    [tableView reloadData];
    return;
  }
  if (self.wii && indexPath.section == 0 && row == 5) {
    // low → medium → high → low. The overlay re-reads the level on the same
    // notification as the on/off switch; no core setting is written.
    DOLPhoneShakeApplySettings(nil, DOLPhoneShakeNextSensitivity(DOLPhoneShakeSensitivity()));
    [tableView reloadData];
    return;
  }
  if (indexPath.section == 0 &&
      ((self.wii && row == 6) || (!self.wii && self.shakeSession && row == 3))) {
    if (!self.snapshot) return;
    NSString* locale = self.labels[@"__locale"];
    const BOOL hasPhysical = DOLHasPhysicalControllerInSnapshot(self.snapshot);
    const auto active = DOLDetectControllerProfileFromSnapshot(self.snapshot, self.slot);
    const std::string idStr = self.gameId.UTF8String ? std::string(self.gameId.UTF8String) : std::string();
    const std::string titleStr = self.gameTitle.UTF8String ? std::string(self.gameTitle.UTF8String) : std::string();
    const BOOL mkwiiPreloaded =
        DolphinControllerProfiles::RecommendedProfileForGame(idStr, titleStr) ==
            DolphinControllerProfiles::ProfileId::MarioKartWii;
    NSString* mkwiiSubtitle = DOLControllerProfileText(@"mkwiiSubtitle", locale);
    if (mkwiiPreloaded) {
      mkwiiSubtitle = [NSString stringWithFormat:@"%@ · %@",
          DOLControllerProfileText(@"preloadedPrefix", locale), mkwiiSubtitle];
    }
    DolphinSessionMenu* child = [self child:DOLMenuChoices title:DOLControllerProfileText(@"row", locale)];
    child.choices = @[
      @{
        @"title": DOLControllerProfileText(@"mkwiiTitle", locale),
        @"subtitle": hasPhysical
            ? mkwiiSubtitle
            : DOLControllerProfileText(@"connectController", locale),
        @"selected": @(active == DolphinControllerProfiles::ProfileId::MarioKartWii),
        @"disabled": @(!hasPhysical),
        @"request": @{@"kind": DOLControllerProfileKind(), @"profile": @"mkwii",
                      @"wii": @(self.wii), @"slot": @(self.slot)},
      },
      @{
        @"title": DOLControllerProfileText(@"standardTitle", locale),
        @"subtitle": hasPhysical
            ? DOLControllerProfileText(@"standardSubtitle", locale)
            : DOLControllerProfileText(@"connectController", locale),
        @"selected": @(active == DolphinControllerProfiles::ProfileId::StandardPhysical),
        @"disabled": @(!hasPhysical),
        @"request": @{@"kind": DOLControllerProfileKind(), @"profile": @"standard_physical",
                      @"wii": @(self.wii), @"slot": @(self.slot)},
      },
    ];
    child.returnPage = self;
    [self.navigationController pushViewController:child animated:YES];
    return;
  }
    if ([self isShakeAssignmentSection:indexPath.section]) {
      if (!self.snapshot) return;
      DolphinSessionMenu* child = [self child:DOLMenuDevices title:[self text:@"chooseInput"]];
      child.binding = @{@"id": DOLShakeAssignmentControlId(), @"group": @"Shake", @"name": @"X/Y/Z"};
      child.returnPage = self;
      [self.navigationController pushViewController:child animated:YES];
      return;
    }
    if (indexPath.section == [self bindingsSection]) {
      DolphinSessionMenu* child = [self child:DOLMenuDevices title:[self text:@"chooseInput"]];
      child.binding = self.snapshot[@"controls"][row];
      child.returnPage = self;
      [self.navigationController pushViewController:child animated:YES];
      return;
    }
    DolphinSessionMenu* child = [self child:DOLMenuChoices title:[self text:(self.wii ? @[@"controllerType", @"player", @"physicalController", @"extension"] : @[@"controllerType", @"player", @"physicalController"])[row]]];
    NSMutableArray* choices = [NSMutableArray array];
    if (row == 0) {
      [choices addObject:@{@"title": @"GameCube", @"wii": @NO}];
      [choices addObject:@{@"title": [self text:@"wiimote"], @"wii": @YES}];
    } else if (row == 1) {
      for (NSInteger index = 0; index < 4; index++)
        [choices addObject:@{@"title": [NSString stringWithFormat:@"%ld", (long)index + 1], @"slot": @(index)}];
    } else if (row == 2) {
      for (NSDictionary* device in self.snapshot[@"devices"]) {
        NSString* name = device[@"name"];
        if (![name hasPrefix:@"MFi/"] && ![name isEqual:self.wii ? @"iOS/4/Touchscreen" : @"iOS/0/Touchscreen"]) continue;
        [choices addObject:@{@"title": name, @"selected": @([name isEqual:self.snapshot[@"device"]]),
          @"request": @{@"kind": @"device", @"device": name, @"wii": @(self.wii), @"slot": @(self.slot)}}];
      }
    } else {
      for (NSDictionary* extension in self.snapshot[@"extensions"])
        [choices addObject:@{@"title": [self controlLabel:extension[@"name"]], @"selected": extension[@"selected"],
          @"request": @{@"kind": @"extension", @"group": extension[@"group"], @"index": extension[@"index"],
            @"wii": @(self.wii), @"slot": @(self.slot)}}];
    }
    child.choices = choices;
    child.returnPage = self;
    [self.navigationController pushViewController:child animated:YES];
  } else if (self.page == DOLMenuDevices) {
    if (row == 0) { [self apply:[self bindingRequest:@""] thenReturn:YES]; return; }
    DolphinSessionMenu* child = [self child:DOLMenuInputs title:[self text:@"chooseInput"]];
    child.choices = self.snapshot[@"devices"][row - 1][@"inputs"];
    [self.navigationController pushViewController:child animated:YES];
  } else if (self.page == DOLMenuInputs) {
    [self apply:[self bindingRequest:self.choices[row][@"expression"]] thenReturn:YES];
  } else if (self.page == DOLMenuChoices) {
    if (row < 0 || row >= self.choices.count) return;
    NSDictionary* choice = self.choices[row];
    if (![choice isKindOfClass:NSDictionary.class]) { [self showFailure]; return; }
    if ([choice[@"disabled"] boolValue]) return;
    if (choice[@"wii"] || choice[@"slot"]) {
      if (choice[@"wii"]) self.returnPage.wii = [choice[@"wii"] boolValue];
      if (choice[@"slot"]) self.returnPage.slot = [choice[@"slot"] integerValue];
      [self.navigationController popViewControllerAnimated:YES];
    } else {
      [self apply:choice[@"request"] thenReturn:NO];
    }
  }
}

- (void)confirmRestart {
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:[self text:@"restart"]
      message:[self text:@"restartHelp"] preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  __weak DolphinSessionMenu* weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"restart"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) {
    if (weakSelf.restartGame) weakSelf.restartGame();
  }]];
  [self presentViewController:alert animated:YES completion:nil];
}

// Follows the session: a portrait-only skin gives the application a portrait
// mask (DOLOrientation), where a landscape-only menu would have no
// orientation in common with it. Landscape when no skin changed the mask.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
  const UIInterfaceOrientationMask session = DOLOrientationGameMask();
  return session != 0 ? session : UIInterfaceOrientationMaskLandscape;
}
- (NSDictionary*)removableCheatAt:(NSIndexPath*)path {
  if(self.loading)return nil;
  if(self.page!=DOLMenuCheats || path.row<5)return nil;
  NSArray* items=[(self.cheatsSnapshot[@"gecko"]?:@[]) arrayByAddingObjectsFromArray:self.cheatsSnapshot[@"actionReplay"]?:@[]];
  NSInteger index=path.row-5;NSDictionary* item=index<(NSInteger)items.count?items[index]:nil;
  return [item[@"userDefined"] boolValue] ? item:nil;
}
- (void)confirmDeleteCheatAt:(NSIndexPath*)path {
  NSDictionary* item=[self removableCheatAt:path];if(!item)return;
  NSString* locale=self.labels[@"__locale"];
  NSString* message=[NeoCheatText(@"deleteConfirm",locale) stringByReplacingOccurrencesOfString:@"{name}" withString:NeoCheatDisplayName(NeoField(item,@"name"))];
  UIAlertController* alert=[UIAlertController alertControllerWithTitle:NeoCheatText(@"deleteCheat",locale) message:message preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:NeoCheatText(@"cancel",locale) style:UIAlertActionStyleCancel handler:nil]];
  NSMutableDictionary* request=[self.cheatsSnapshot mutableCopy];
  [request addEntriesFromDictionary:item];request[@"kind"]=@"delete";
  __weak DolphinSessionMenu* weakSelf=self;
  [alert addAction:[UIAlertAction actionWithTitle:NeoCheatText(@"deleteCheat",locale) style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction* action){
    DolphinSessionMenu* menu=weakSelf;if(!menu || menu.loading)return;
    menu.loading=YES;menu.navigationItem.rightBarButtonItem.enabled=NO;
    void (^finished)(NSDictionary*)=^(NSDictionary* result){dispatch_async(dispatch_get_main_queue(),^{
      DolphinSessionMenu* screen=weakSelf;if(!screen)return;
      screen.loading=NO;screen.navigationItem.rightBarButtonItem.enabled=YES;
      NSString* message=NeoCheatText([result[@"success"] boolValue]?@"deleted":NeoField(result,@"errorKey"),locale);
      screen.stateMessage=message;screen.navigationItem.prompt=message;
      [screen reloadCheats];
    });};
    menu.performCheatCommand(request,^(BOOL success,NSDictionary* result){finished(result?:NeoCheatFailure(@"writeFailed"));});
  }]];
  [self presentViewController:alert animated:YES completion:nil];
}
- (UISwipeActionsConfiguration*)tableView:(UITableView*)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath*)path {
  if(![self removableCheatAt:path])return nil;
  __weak DolphinSessionMenu* weakSelf=self;
  UIContextualAction* action=[UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:NeoCheatText(@"deleteCheat",self.labels[@"__locale"]) handler:^(__unused UIContextualAction* action,__unused UIView* view,void (^completion)(BOOL)){
    completion(NO);[weakSelf confirmDeleteCheatAt:path];
  }];
  UISwipeActionsConfiguration* config=[UISwipeActionsConfiguration configurationWithActions:@[action]];config.performsFirstActionWithFullSwipe=NO;return config;
}
- (UIContextMenuConfiguration*)tableView:(UITableView*)tableView contextMenuConfigurationForRowAtIndexPath:(NSIndexPath*)path point:(CGPoint)point {
  if(![self removableCheatAt:path])return nil;
  __weak DolphinSessionMenu* weakSelf=self;
  return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu*(NSArray<UIMenuElement*>* suggested){
    UIAction* action=[UIAction actionWithTitle:NeoCheatText(@"deleteCheat",self.labels[@"__locale"]) image:[UIImage systemImageNamed:@"trash"] identifier:nil handler:^(__unused UIAction* selected){[weakSelf confirmDeleteCheatAt:path];}];
    action.attributes=UIMenuElementAttributesDestructive;return [UIMenu menuWithTitle:@"" children:@[action]];
  }];
}

@end
