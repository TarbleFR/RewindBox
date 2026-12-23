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
  DOLMenuTouchControls, DOLMenuNetPlay, DOLMenuInternalSettings, DOLMenuSkins
};

static NSString* DOLUnifiedCatalogMenuText(NSString* key, NSString* _Nullable locale) {
  static NSDictionary<NSString*, NSDictionary<NSString*, NSString*>*>* table;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    table = @{
      @"en": @{
        @"skinRow": @"Controller skin",
        @"skinDefault": @"Default touch pad",
        @"skinNoneInstalled": @"Default touch pad · Add skins in Consoles › Skins",
        @"skinFooter": @"Applies installed GameCube/Wii skins from the unified catalog (Documents/Libretro/Skins) live for portrait and landscape. Download or import more in Consoles › Skins.",
        @"hdTexturesDetail": @"Unified HD catalog · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"Touch vibrations",
        @"touchHapticsDetail": @"Button haptics and phone rumble while playing by touch",
      },
      @"fr": @{
        @"skinRow": @"Skin manette",
        @"skinDefault": @"Pad tactile par défaut",
        @"skinNoneInstalled": @"Pad par défaut · Ajoutez des skins dans Consoles › Skins",
        @"skinFooter": @"Applique en direct les skins GameCube/Wii installés depuis le catalogue unifié (Documents/Libretro/Skins) en portrait et paysage. Ajoutez-en d’autres dans Consoles › Skins.",
        @"hdTexturesDetail": @"Catalogue HD unifié · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"Vibrations tactiles",
        @"touchHapticsDetail": @"Retour haptique des touches et vibrations du téléphone en tactile",
      },
      @"de": @{
        @"skinRow": @"Controller-Skin",
        @"skinDefault": @"Standard-Touchpad",
        @"skinNoneInstalled": @"Standard-Touchpad · Skins in Konsolen › Skins hinzufügen",
        @"skinFooter": @"Wendet installierte GameCube/Wii-Skins aus dem einheitlichen Katalog sofort im Hoch- und Querformat an. Weitere in Konsolen › Skins.",
        @"hdTexturesDetail": @"Einheitlicher HD-Katalog · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"Touch-Vibrationen",
        @"touchHapticsDetail": @"Tastenhaptik und Telefon-Vibration beim Spielen per Touch",
      },
      @"es": @{
        @"skinRow": @"Skin de mando",
        @"skinDefault": @"Panel táctil predeterminado",
        @"skinNoneInstalled": @"Panel predeterminado · Añade skins en Consolas › Skins",
        @"skinFooter": @"Aplica al instante las skins de GameCube/Wii instaladas del catálogo unificado en vertical y horizontal. Añade más en Consolas › Skins.",
        @"hdTexturesDetail": @"Catálogo HD unificado · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"Vibraciones táctiles",
        @"touchHapticsDetail": @"Háptica de botones y vibración del teléfono al jugar por toque",
      },
      @"it": @{
        @"skinRow": @"Skin controller",
        @"skinDefault": @"Pad touch predefinito",
        @"skinNoneInstalled": @"Pad predefinito · Aggiungi skin in Console › Skin",
        @"skinFooter": @"Applica subito le skin GameCube/Wii installate dal catalogo unificato in verticale e orizzontale. Aggiungine altre in Console › Skin.",
        @"hdTexturesDetail": @"Catalogo HD unificato · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"Vibrazioni touch",
        @"touchHapticsDetail": @"Feedback aptico dei tasti e vibrazione del telefono in touch",
      },
      @"pt": @{
        @"skinRow": @"Skin do comando",
        @"skinDefault": @"Controlo tátil predefinido",
        @"skinNoneInstalled": @"Predefinido · Adicione skins em Consolas › Skins",
        @"skinFooter": @"Aplica imediatamente as skins GameCube/Wii instaladas do catálogo unificado em retrato e paisagem. Adicione mais em Consolas › Skins.",
        @"hdTexturesDetail": @"Catálogo HD unificado · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"Vibrações táteis",
        @"touchHapticsDetail": @"Háptica dos botões e vibração do telemóvel em modo tátil",
      },
      @"ru": @{
        @"skinRow": @"Скин контроллера",
        @"skinDefault": @"Стандартная сенсорная панель",
        @"skinNoneInstalled": @"По умолчанию · Добавьте скины в Консоли › Скины",
        @"skinFooter": @"Сразу применяет установленные скины GameCube/Wii из единого каталога для портретной и альбомной ориентации.",
        @"hdTexturesDetail": @"Единый каталог HD · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"Сенсорная вибрация",
        @"touchHapticsDetail": @"Отклик кнопок и вибрация телефона при сенсорном управлении",
      },
      @"id": @{
        @"skinRow": @"Skin kontroler",
        @"skinDefault": @"Pad sentuh bawaan",
        @"skinNoneInstalled": @"Pad bawaan · Tambah skin di Konsol › Skin",
        @"skinFooter": @"Menerapkan langsung skin GameCube/Wii terpasang dari katalog terpadu untuk potret dan lanskap.",
        @"hdTexturesDetail": @"Katalog HD terpadu · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"Getaran sentuh",
        @"touchHapticsDetail": @"Haptik tombol dan getaran ponsel saat bermain dengan sentuhan",
      },
      @"ja": @{
        @"skinRow": @"コントローラースキン",
        @"skinDefault": @"デフォルトのタッチパッド",
        @"skinNoneInstalled": @"デフォルト · 本体 › スキンから追加",
        @"skinFooter": @"統合カタログからインストール済みのGameCube/Wiiスキンを縦横で即時適用します。",
        @"hdTexturesDetail": @"統合HDカタログ · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"タッチ振動",
        @"touchHapticsDetail": @"タッチ操作時のボタン触覚フィードバックと端末振動",
      },
      @"ko": @{
        @"skinRow": @"컨트롤러 스킨",
        @"skinDefault": @"기본 터치 패드",
        @"skinNoneInstalled": @"기본값 · 콘솔 › 스킨에서 추가",
        @"skinFooter": @"통합 카탈로그에서 설치한 GameCube/Wii 스킨을 세로 및 가로 화면에 즉시 적용합니다.",
        @"hdTexturesDetail": @"통합 HD 카탈로그 · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"터치 진동",
        @"touchHapticsDetail": @"터치 플레이 시 버튼 햅틱 및 기기 진동",
      },
      @"zh": @{
        @"skinRow": @"手柄皮肤",
        @"skinDefault": @"默认触控手柄",
        @"skinNoneInstalled": @"默认 · 在主机 › 皮肤中添加",
        @"skinFooter": @"即时应用统一目录中已安装的 GameCube/Wii 皮肤（支持竖屏与横屏）。",
        @"hdTexturesDetail": @"统一高清目录 · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"触控振动",
        @"touchHapticsDetail": @"触控游玩时的按键触感反馈与手机振动",
      },
      @"zh_Hant": @{
        @"skinRow": @"手把外觀",
        @"skinDefault": @"預設觸控手把",
        @"skinNoneInstalled": @"預設 · 在主機 › 外觀中新增",
        @"skinFooter": @"即時套用統一目錄中已安裝的 GameCube/Wii 外觀（支援直向與橫向）。",
        @"hdTexturesDetail": @"統一高畫質目錄 · PNG · DDS",
        @"nativeCheatsBtn": @"Gecko / AR",
        @"touchHapticsRow": @"觸控振動",
        @"touchHapticsDetail": @"觸控遊玩時的按鍵觸覺回饋與手機振動",
      },
    };
  });
  NSString* lang = [[locale ?: @"en" stringByReplacingOccurrencesOfString:@"-" withString:@"_"] copy];
  if ([lang hasPrefix:@"zh_Hant"] || [lang hasPrefix:@"zh_TW"] || [lang hasPrefix:@"zh_HK"] || [lang hasPrefix:@"zh_MO"]) {
    lang = @"zh_Hant";
  } else {
    lang = [lang componentsSeparatedByString:@"_"].firstObject.lowercaseString ?: @"en";
  }
  return table[lang][key] ?: table[@"en"][key] ?: key;
}

static NSString* DOLInternalSettingsText(NSString* key, NSString* _Nullable locale) {
  static NSDictionary<NSString*, NSDictionary<NSString*, NSString*>*>* table;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    table = @{
      @"en": @{
        @"menuTitle": @"Dolphin internal settings",
        @"menuSubtitle": @"CPU · Dual Core · Shaders · Audio",
        @"secStatus": @"Active engine status",
        @"secCore": @"Core & CPU",
        @"secGraphics": @"Internal graphics & shaders",
        @"secAudio": @"Internal audio",
        @"secRestart": @"Apply changes",
        @"statusCpu": @"CPU core",
        @"statusGfx": @"Graphics backend",
        @"statusVersion": @"Dolphin version & game",
        @"dualCoreActive": @"Dual Core",
        @"singleCoreActive": @"Single Core",
        @"dualCore": @"Dual Core (parallel CPU/GPU)",
        @"syncGpu": @"Synchronize GPU thread",
        @"syncOnSkipIdle": @"Sync on Skip Idle",
        @"cpuClock": @"CPU clock override",
        @"emulationSpeed": @"Speed limit",
        @"fastDiscSpeed": @"Fast disc speed",
        @"mmu": @"MMU (Full memory emulation)",
        @"shaderMode": @"Shader compilation",
        @"shaderSync": @"Synchronous",
        @"shaderUberExcl": @"Exclusive Ubershaders",
        @"shaderUberHybrid": @"Hybrid Ubershaders",
        @"shaderSkip": @"Async (Skip drawing)",
        @"msaa": @"Anti-aliasing (MSAA)",
        @"ssaa": @"SSAA (Supersampling)",
        @"gpuTexDecode": @"GPU texture decoding",
        @"backendMT": @"Backend multithreading",
        @"forceTrueColor": @"Force 24-bit color",
        @"pixelLighting": @"Per-pixel lighting",
        @"copyEfbScaled": @"Scaled EFB copy",
        @"immediateXfb": @"Immediate XFB",
        @"skipDupXfbs": @"Skip duplicate XFBs",
        @"fastTexSampling": @"Fast texture sampling",
        @"disableCopyFilter": @"Disable copy filter",
        @"disableFog": @"Disable fog",
        @"widescreenHack": @"Widescreen hack (16:9)",
        @"dspHle": @"DSP audio engine",
        @"dspHleVal": @"DSP HLE (Fast)",
        @"dspLleVal": @"DSP LLE (Accurate)",
        @"audioFillGaps": @"Audio stretching (Fill Gaps)",
        @"audioVolume": @"Internal volume",
        @"audioMuted": @"Mute audio",
        @"default100": @"100% (Default)",
        @"unlimited": @"Unlimited",
        @"hardcoreLocked": @"Locked (RA Hardcore)",
        @"restartHint": @"Restart required",
        @"footerCore": @"Dual Core is enabled by default (except in RetroAchievements Hardcore mode). Changes to Dual Core, SyncGPU, MMU, or DSP apply after restarting the game.",
        @"footerGraphics": @"Internal graphics and shader settings apply immediately and are saved for future sessions.",
        @"footerAudio": @"Volume and audio stretching apply live; switching between DSP HLE and DSP LLE requires a restart.",
      },
      @"fr": @{
        @"menuTitle": @"Paramètres internes Dolphin",
        @"menuSubtitle": @"CPU · Dual Core · Shaders · Audio",
        @"secStatus": @"État actif du moteur",
        @"secCore": @"Cœur & CPU",
        @"secGraphics": @"Graphismes & Shaders internes",
        @"secAudio": @"Audio interne",
        @"secRestart": @"Appliquer les changements",
        @"statusCpu": @"Processeur (CPU)",
        @"statusGfx": @"Backend graphique",
        @"statusVersion": @"Version Dolphin & Jeu",
        @"dualCoreActive": @"Dual Core",
        @"singleCoreActive": @"Mono-cœur",
        @"dualCore": @"Dual Core (CPU/GPU parallèles)",
        @"syncGpu": @"Synchroniser le thread GPU",
        @"syncOnSkipIdle": @"Sync sur Skip Idle",
        @"cpuClock": @"Horloge CPU (Overclock)",
        @"emulationSpeed": @"Limite de vitesse",
        @"fastDiscSpeed": @"Lecture disque rapide",
        @"mmu": @"MMU (Émulation mémoire complète)",
        @"shaderMode": @"Compilation des shaders",
        @"shaderSync": @"Synchrone",
        @"shaderUberExcl": @"Ubershaders exclusifs",
        @"shaderUberHybrid": @"Ubershaders hybrides",
        @"shaderSkip": @"Asynchrone (Ignorer le dessin)",
        @"msaa": @"Anti-crénelage (MSAA)",
        @"ssaa": @"SSAA (Super-échantillonnage)",
        @"gpuTexDecode": @"Décodage GPU des textures",
        @"backendMT": @"Multithreading backend",
        @"forceTrueColor": @"Forcer les vraies couleurs (24 bits)",
        @"pixelLighting": @"Éclairage par pixel",
        @"copyEfbScaled": @"Copie EFB mise à l’échelle",
        @"immediateXfb": @"Affichage XFB immédiat",
        @"skipDupXfbs": @"Ignorer les XFB dupliqués",
        @"fastTexSampling": @"Échantillonnage textures rapide",
        @"disableCopyFilter": @"Désactiver le filtre de copie",
        @"disableFog": @"Désactiver le brouillard",
        @"widescreenHack": @"Hack grand écran (16:9)",
        @"dspHle": @"Moteur audio DSP",
        @"dspHleVal": @"DSP HLE (Rapide)",
        @"dspLleVal": @"DSP LLE (Précis)",
        @"audioFillGaps": @"Étirement audio (Fill Gaps)",
        @"audioVolume": @"Volume interne",
        @"audioMuted": @"Couper le son (Muet)",
        @"default100": @"100 % (Défaut)",
        @"unlimited": @"Illimitée",
        @"hardcoreLocked": @"Verrouillé (Hardcore RA)",
        @"restartHint": @"Redémarrage requis",
        @"footerCore": @"Dual Core est activé par défaut (hors mode Hardcore RetroAchievements). Les changements de Dual Core, SyncGPU, MMU ou DSP prennent effet après redémarrage du jeu.",
        @"footerGraphics": @"Les réglages graphiques et shaders internes s’appliquent immédiatement et sont conservés pour les sessions suivantes.",
        @"footerAudio": @"Le volume et l’étirement audio s’appliquent en direct ; le passage entre DSP HLE et DSP LLE nécessite un redémarrage.",
      },
      @"de": @{
        @"menuTitle": @"Interne Dolphin-Einstellungen",
        @"menuSubtitle": @"CPU · Dual Core · Shader · Audio",
        @"secStatus": @"Aktiver Engine-Status",
        @"secCore": @"Kern & CPU",
        @"secGraphics": @"Interne Grafik & Shader",
        @"secAudio": @"Internes Audio",
        @"secRestart": @"Änderungen anwenden",
        @"statusCpu": @"CPU-Kern",
        @"statusGfx": @"Grafik-Backend",
        @"statusVersion": @"Dolphin-Version & Spiel",
        @"dualCoreActive": @"Dual Core",
        @"singleCoreActive": @"Single Core",
        @"dualCore": @"Dual Core (CPU/GPU parallel)",
        @"syncGpu": @"GPU-Thread synchronisieren",
        @"syncOnSkipIdle": @"Sync bei Skip Idle",
        @"cpuClock": @"CPU-Takt (Übertaktung)",
        @"emulationSpeed": @"Geschwindigkeitslimit",
        @"fastDiscSpeed": @"Schnelle Disc-Geschwindigkeit",
        @"mmu": @"MMU (Vollständige Speicheremulation)",
        @"shaderMode": @"Shader-Kompilierung",
        @"shaderSync": @"Synchron",
        @"shaderUberExcl": @"Exklusive Ubershader",
        @"shaderUberHybrid": @"Hybride Ubershader",
        @"shaderSkip": @"Asynchron (Zeichnen überspringen)",
        @"msaa": @"Kantenglättung (MSAA)",
        @"ssaa": @"SSAA (Supersampling)",
        @"gpuTexDecode": @"GPU-Texturdekodierung",
        @"backendMT": @"Backend-Multithreading",
        @"forceTrueColor": @"24-Bit-Farben erzwingen",
        @"pixelLighting": @"Per-Pixel-Beleuchtung",
        @"copyEfbScaled": @"Skalierte EFB-Kopie",
        @"immediateXfb": @"Sofortiges XFB",
        @"skipDupXfbs": @"Doppelte XFBs überspringen",
        @"fastTexSampling": @"Schnelles Textur-Sampling",
        @"disableCopyFilter": @"Kopierfilter deaktivieren",
        @"disableFog": @"Nebel deaktivieren",
        @"widescreenHack": @"Breitbild-Hack (16:9)",
        @"dspHle": @"DSP-Audio-Engine",
        @"dspHleVal": @"DSP HLE (Schnell)",
        @"dspLleVal": @"DSP LLE (Genau)",
        @"audioFillGaps": @"Audio-Dehnung (Fill Gaps)",
        @"audioVolume": @"Interne Lautstärke",
        @"audioMuted": @"Ton stummschalten",
        @"default100": @"100 % (Standard)",
        @"unlimited": @"Unbegrenzt",
        @"hardcoreLocked": @"Gesperrt (RA Hardcore)",
        @"restartHint": @"Neustart erforderlich",
        @"footerCore": @"Dual Core ist standardmäßig aktiv (außer im RetroAchievements-Hardcore-Modus). Änderungen an Dual Core, SyncGPU, MMU oder DSP erfordern einen Neustart.",
        @"footerGraphics": @"Interne Grafik- und Shader-Einstellungen werden sofort angewendet und gespeichert.",
        @"footerAudio": @"Lautstärke und Audio-Dehnung wirken sofort; ein Wechsel zwischen DSP HLE und LLE erfordert einen Neustart.",
      },
      @"es": @{
        @"menuTitle": @"Ajustes internos de Dolphin",
        @"menuSubtitle": @"CPU · Dual Core · Shaders · Audio",
        @"secStatus": @"Estado activo del motor",
        @"secCore": @"Núcleo y CPU",
        @"secGraphics": @"Gráficos y shaders internos",
        @"secAudio": @"Audio interno",
        @"secRestart": @"Aplicar cambios",
        @"statusCpu": @"Núcleo CPU",
        @"statusGfx": @"Backend gráfico",
        @"statusVersion": @"Versión de Dolphin y juego",
        @"dualCoreActive": @"Dual Core",
        @"singleCoreActive": @"Un núcleo",
        @"dualCore": @"Dual Core (CPU/GPU paralelos)",
        @"syncGpu": @"Sincronizar hilo GPU",
        @"syncOnSkipIdle": @"Sincronizar en Skip Idle",
        @"cpuClock": @"Reloj CPU (Overclock)",
        @"emulationSpeed": @"Límite de velocidad",
        @"fastDiscSpeed": @"Lectura rápida de disco",
        @"mmu": @"MMU (Emulación completa de memoria)",
        @"shaderMode": @"Compilación de shaders",
        @"shaderSync": @"Síncrona",
        @"shaderUberExcl": @"Ubershaders exclusivos",
        @"shaderUberHybrid": @"Ubershaders híbridos",
        @"shaderSkip": @"Asíncrona (Omitir dibujo)",
        @"msaa": @"Antialiasing (MSAA)",
        @"ssaa": @"SSAA (Supermuestreo)",
        @"gpuTexDecode": @"Decodificación GPU de texturas",
        @"backendMT": @"Multihilo del backend",
        @"forceTrueColor": @"Forzar color de 24 bits",
        @"pixelLighting": @"Iluminación por píxel",
        @"copyEfbScaled": @"Copia EFB escalada",
        @"immediateXfb": @"XFB inmediato",
        @"skipDupXfbs": @"Omitir XFB duplicados",
        @"fastTexSampling": @"Muestreo rápido de texturas",
        @"disableCopyFilter": @"Desactivar filtro de copia",
        @"disableFog": @"Desactivar niebla",
        @"widescreenHack": @"Hack panorámico (16:9)",
        @"dspHle": @"Motor de audio DSP",
        @"dspHleVal": @"DSP HLE (Rápido)",
        @"dspLleVal": @"DSP LLE (Preciso)",
        @"audioFillGaps": @"Estiramiento de audio (Fill Gaps)",
        @"audioVolume": @"Volumen interno",
        @"audioMuted": @"Silenciar audio",
        @"default100": @"100 % (Predeterminado)",
        @"unlimited": @"Ilimitada",
        @"hardcoreLocked": @"Bloqueado (Hardcore RA)",
        @"restartHint": @"Requiere reinicio",
        @"footerCore": @"Dual Core está activado por defecto (salvo en modo Hardcore de RetroAchievements). Los cambios en Dual Core, SyncGPU, MMU o DSP requieren reiniciar el juego.",
        @"footerGraphics": @"Los ajustes internos de gráficos y shaders se aplican al instante y se guardan para próximas sesiones.",
        @"footerAudio": @"El volumen y el estiramiento de audio se aplican en directo; cambiar entre DSP HLE y LLE requiere reiniciar.",
      },
      @"it": @{
        @"menuTitle": @"Impostazioni interne Dolphin",
        @"menuSubtitle": @"CPU · Dual Core · Shader · Audio",
        @"secStatus": @"Stato attivo del motore",
        @"secCore": @"Core e CPU",
        @"secGraphics": @"Grafica e shader interni",
        @"secAudio": @"Audio interno",
        @"secRestart": @"Applica modifiche",
        @"statusCpu": @"Core CPU",
        @"statusGfx": @"Backend grafico",
        @"statusVersion": @"Versione Dolphin e gioco",
        @"dualCoreActive": @"Dual Core",
        @"singleCoreActive": @"Single Core",
        @"dualCore": @"Dual Core (CPU/GPU paralleli)",
        @"syncGpu": @"Sincronizza thread GPU",
        @"syncOnSkipIdle": @"Sync su Skip Idle",
        @"cpuClock": @"Clock CPU (Overclock)",
        @"emulationSpeed": @"Limite velocità",
        @"fastDiscSpeed": @"Lettura disco veloce",
        @"mmu": @"MMU (Emulazione memoria completa)",
        @"shaderMode": @"Compilazione shader",
        @"shaderSync": @"Sincrona",
        @"shaderUberExcl": @"Ubershader esclusivi",
        @"shaderUberHybrid": @"Ubershader ibridi",
        @"shaderSkip": @"Asincrona (Salta disegno)",
        @"msaa": @"Anti-aliasing (MSAA)",
        @"ssaa": @"SSAA (Supersampling)",
        @"gpuTexDecode": @"Decodifica GPU texture",
        @"backendMT": @"Multithreading backend",
        @"forceTrueColor": @"Forza colori a 24 bit",
        @"pixelLighting": @"Illuminazione per pixel",
        @"copyEfbScaled": @"Copia EFB scalata",
        @"immediateXfb": @"XFB immediato",
        @"skipDupXfbs": @"Salta XFB duplicati",
        @"fastTexSampling": @"Campionamento texture veloce",
        @"disableCopyFilter": @"Disattiva filtro copia",
        @"disableFog": @"Disattiva nebbia",
        @"widescreenHack": @"Hack widescreen (16:9)",
        @"dspHle": @"Motore audio DSP",
        @"dspHleVal": @"DSP HLE (Veloce)",
        @"dspLleVal": @"DSP LLE (Accurato)",
        @"audioFillGaps": @"Estensione audio (Fill Gaps)",
        @"audioVolume": @"Volume interno",
        @"audioMuted": @"Disattiva audio",
        @"default100": @"100% (Predefinito)",
        @"unlimited": @"Illimitata",
        @"hardcoreLocked": @"Bloccato (RA Hardcore)",
        @"restartHint": @"Riavvio richiesto",
        @"footerCore": @"Dual Core è attivo per impostazione predefinita (tranne in modalità Hardcore RetroAchievements). Le modifiche a Dual Core, SyncGPU, MMU o DSP richiedono il riavvio.",
        @"footerGraphics": @"Le impostazioni interne di grafica e shader si applicano subito e vengono salvate.",
        @"footerAudio": @"Volume ed estensione audio si applicano subito; il cambio tra DSP HLE e LLE richiede il riavvio.",
      },
      @"pt": @{
        @"menuTitle": @"Definições internas do Dolphin",
        @"menuSubtitle": @"CPU · Dual Core · Shaders · Áudio",
        @"secStatus": @"Estado ativo do motor",
        @"secCore": @"Núcleo e CPU",
        @"secGraphics": @"Gráficos e shaders internos",
        @"secAudio": @"Áudio interno",
        @"secRestart": @"Aplicar alterações",
        @"statusCpu": @"Núcleo CPU",
        @"statusGfx": @"Backend gráfico",
        @"statusVersion": @"Versão do Dolphin e jogo",
        @"dualCoreActive": @"Dual Core",
        @"singleCoreActive": @"Núcleo único",
        @"dualCore": @"Dual Core (CPU/GPU paralelos)",
        @"syncGpu": @"Sincronizar thread GPU",
        @"syncOnSkipIdle": @"Sincronizar em Skip Idle",
        @"cpuClock": @"Clock da CPU (Overclock)",
        @"emulationSpeed": @"Limite de velocidade",
        @"fastDiscSpeed": @"Leitura rápida do disco",
        @"mmu": @"MMU (Emulação completa de memória)",
        @"shaderMode": @"Compilação de shaders",
        @"shaderSync": @"Síncrona",
        @"shaderUberExcl": @"Ubershaders exclusivos",
        @"shaderUberHybrid": @"Ubershaders híbridos",
        @"shaderSkip": @"Assíncrona (Ignorar desenho)",
        @"msaa": @"Antisserrilhamento (MSAA)",
        @"ssaa": @"SSAA (Superamostragem)",
        @"gpuTexDecode": @"Decodificação GPU de texturas",
        @"backendMT": @"Multithreading do backend",
        @"forceTrueColor": @"Forçar cor de 24 bits",
        @"pixelLighting": @"Iluminação por pixel",
        @"copyEfbScaled": @"Cópia EFB escalada",
        @"immediateXfb": @"XFB imediato",
        @"skipDupXfbs": @"Ignorar XFBs duplicados",
        @"fastTexSampling": @"Amostragem rápida de texturas",
        @"disableCopyFilter": @"Desativar filtro de cópia",
        @"disableFog": @"Desativar neblina",
        @"widescreenHack": @"Hack widescreen (16:9)",
        @"dspHle": @"Motor de áudio DSP",
        @"dspHleVal": @"DSP HLE (Rápido)",
        @"dspLleVal": @"DSP LLE (Preciso)",
        @"audioFillGaps": @"Alongamento de áudio (Fill Gaps)",
        @"audioVolume": @"Volume interno",
        @"audioMuted": @"Silenciar áudio",
        @"default100": @"100% (Padrão)",
        @"unlimited": @"Ilimitada",
        @"hardcoreLocked": @"Bloqueado (RA Hardcore)",
        @"restartHint": @"Reinício necessário",
        @"footerCore": @"Dual Core fica ativado por padrão (exceto no modo Hardcore RetroAchievements). Alterações em Dual Core, SyncGPU, MMU ou DSP exigem reiniciar o jogo.",
        @"footerGraphics": @"Os ajustes internos de gráficos e shaders são aplicados imediatamente e salvos.",
        @"footerAudio": @"Volume e alongamento de áudio são aplicados ao vivo; alternar entre DSP HLE e LLE exige reinício.",
      },
      @"ru": @{
        @"menuTitle": @"Внутренние настройки Dolphin",
        @"menuSubtitle": @"CPU · Dual Core · Шейдеры · Звук",
        @"secStatus": @"Текущее состояние движка",
        @"secCore": @"Ядро и CPU",
        @"secGraphics": @"Внутренняя графика и шейдеры",
        @"secAudio": @"Внутренний звук",
        @"secRestart": @"Применить изменения",
        @"statusCpu": @"Ядро CPU",
        @"statusGfx": @"Графический бэкенд",
        @"statusVersion": @"Версия Dolphin и игра",
        @"dualCoreActive": @"Dual Core",
        @"singleCoreActive": @"Одно ядро",
        @"dualCore": @"Dual Core (параллельно CPU/GPU)",
        @"syncGpu": @"Синхронизация потока GPU",
        @"syncOnSkipIdle": @"Синхронизация Skip Idle",
        @"cpuClock": @"Частота CPU (Разгон)",
        @"emulationSpeed": @"Лимит скорости",
        @"fastDiscSpeed": @"Быстрое чтение диска",
        @"mmu": @"MMU (Полная эмуляция памяти)",
        @"shaderMode": @"Компиляция шейдеров",
        @"shaderSync": @"Синхронная",
        @"shaderUberExcl": @"Только убершейдеры",
        @"shaderUberHybrid": @"Гибридные убершейдеры",
        @"shaderSkip": @"Асинхронная (Пропуск отрисовки)",
        @"msaa": @"Сглаживание (MSAA)",
        @"ssaa": @"SSAA (Суперсэмплинг)",
        @"gpuTexDecode": @"GPU-декодирование текстур",
        @"backendMT": @"Многопоточность бэкенда",
        @"forceTrueColor": @"Принудительный 24-бит цвет",
        @"pixelLighting": @"Попиксельное освещение",
        @"copyEfbScaled": @"Масштабируемая копия EFB",
        @"immediateXfb": @"Мгновенный XFB",
        @"skipDupXfbs": @"Пропуск дубликатов XFB",
        @"fastTexSampling": @"Быстрая выборка текстур",
        @"disableCopyFilter": @"Отключить фильтр копирования",
        @"disableFog": @"Отключить туман",
        @"widescreenHack": @"Широкоэкранный хак (16:9)",
        @"dspHle": @"Аудиодвижок DSP",
        @"dspHleVal": @"DSP HLE (Быстро)",
        @"dspLleVal": @"DSP LLE (Точно)",
        @"audioFillGaps": @"Растяжение звука (Fill Gaps)",
        @"audioVolume": @"Внутренняя громкость",
        @"audioMuted": @"Отключить звук",
        @"default100": @"100% (По умолчанию)",
        @"unlimited": @"Без ограничения",
        @"hardcoreLocked": @"Заблокировано (RA Hardcore)",
        @"restartHint": @"Требуется перезапуск",
        @"footerCore": @"Dual Core включён по умолчанию (кроме режима RetroAchievements Hardcore). Изменения Dual Core, SyncGPU, MMU и DSP требуют перезапуска игры.",
        @"footerGraphics": @"Внутренние настройки графики и шейдеров применяются сразу и сохраняются.",
        @"footerAudio": @"Громкость и растяжение звука применяются сразу; смена DSP HLE/LLE требует перезапуска.",
      },
      @"id": @{
        @"menuTitle": @"Pengaturan internal Dolphin",
        @"menuSubtitle": @"CPU · Dual Core · Shader · Audio",
        @"secStatus": @"Status mesin aktif",
        @"secCore": @"Inti & CPU",
        @"secGraphics": @"Grafis & shader internal",
        @"secAudio": @"Audio internal",
        @"secRestart": @"Terapkan perubahan",
        @"statusCpu": @"Inti CPU",
        @"statusGfx": @"Backend grafis",
        @"statusVersion": @"Versi Dolphin & game",
        @"dualCoreActive": @"Dual Core",
        @"singleCoreActive": @"Single Core",
        @"dualCore": @"Dual Core (CPU/GPU paralel)",
        @"syncGpu": @"Sinkronkan thread GPU",
        @"syncOnSkipIdle": @"Sinkronkan Skip Idle",
        @"cpuClock": @"Kecepatan clock CPU",
        @"emulationSpeed": @"Batas kecepatan",
        @"fastDiscSpeed": @"Kecepatan disc cepat",
        @"mmu": @"MMU (Emulasi memori penuh)",
        @"shaderMode": @"Kompilasi shader",
        @"shaderSync": @"Sinkron",
        @"shaderUberExcl": @"Ubershader eksklusif",
        @"shaderUberHybrid": @"Ubershader hibrida",
        @"shaderSkip": @"Asinkron (Lewati gambar)",
        @"msaa": @"Anti-aliasing (MSAA)",
        @"ssaa": @"SSAA (Supersampling)",
        @"gpuTexDecode": @"Dekode tekstur GPU",
        @"backendMT": @"Multithreading backend",
        @"forceTrueColor": @"Paksa warna 24-bit",
        @"pixelLighting": @"Pencahayaan per-piksel",
        @"copyEfbScaled": @"Salinan EFB terskala",
        @"immediateXfb": @"XFB langsung",
        @"skipDupXfbs": @"Lewati XFB duplikat",
        @"fastTexSampling": @"Sampling tekstur cepat",
        @"disableCopyFilter": @"Nonaktifkan filter salin",
        @"disableFog": @"Nonaktifkan kabut",
        @"widescreenHack": @"Hack layar lebar (16:9)",
        @"dspHle": @"Mesin audio DSP",
        @"dspHleVal": @"DSP HLE (Cepat)",
        @"dspLleVal": @"DSP LLE (Akurat)",
        @"audioFillGaps": @"Peregangan audio (Fill Gaps)",
        @"audioVolume": @"Volume internal",
        @"audioMuted": @"Bisukan audio",
        @"default100": @"100% (Default)",
        @"unlimited": @"Tanpa batas",
        @"hardcoreLocked": @"Terkunci (RA Hardcore)",
        @"restartHint": @"Perlu mulai ulang",
        @"footerCore": @"Dual Core aktif secara default (kecuali mode RetroAchievements Hardcore). Perubahan Dual Core, SyncGPU, MMU, atau DSP berlaku setelah mulai ulang.",
        @"footerGraphics": @"Pengaturan grafis dan shader internal langsung berlaku dan disimpan.",
        @"footerAudio": @"Volume dan peregangan audio langsung berlaku; perubahan DSP HLE/LLE perlu mulai ulang.",
      },
      @"ja": @{
        @"menuTitle": @"Dolphin 内部設定",
        @"menuSubtitle": @"CPU · デュアルコア · シェーダー · 音声",
        @"secStatus": @"稼働中のエンジン状態",
        @"secCore": @"コアと CPU",
        @"secGraphics": @"内部グラフィックスとシェーダー",
        @"secAudio": @"内部オーディオ",
        @"secRestart": @"変更を適用",
        @"statusCpu": @"CPU コア",
        @"statusGfx": @"グラフィックスバックエンド",
        @"statusVersion": @"Dolphin バージョンとゲーム",
        @"dualCoreActive": @"デュアルコア",
        @"singleCoreActive": @"シングルコア",
        @"dualCore": @"デュアルコア (CPU/GPU 並列)",
        @"syncGpu": @"GPU スレッド同期",
        @"syncOnSkipIdle": @"Skip Idle 時に同期",
        @"cpuClock": @"CPU クロック倍率",
        @"emulationSpeed": @"速度制限",
        @"fastDiscSpeed": @"高速ディスク読み込み",
        @"mmu": @"MMU (完全メモリエミュレーション)",
        @"shaderMode": @"シェーダーコンパイル",
        @"shaderSync": @"同期",
        @"shaderUberExcl": @"専用ウーバーシェーダー",
        @"shaderUberHybrid": @"ハイブリッドウーバーシェーダー",
        @"shaderSkip": @"非同期 (描画スキップ)",
        @"msaa": @"アンチエイリアス (MSAA)",
        @"ssaa": @"SSAA (スーパーサンプリング)",
        @"gpuTexDecode": @"GPU テクスチャデコード",
        @"backendMT": @"バックエンドマルチスレッド",
        @"forceTrueColor": @"24ビットカラー強制",
        @"pixelLighting": @"ピクセル単位ライティング",
        @"copyEfbScaled": @"EFB コピーのスケーリング",
        @"immediateXfb": @"即時 XFB 出力",
        @"skipDupXfbs": @"重複 XFB をスキップ",
        @"fastTexSampling": @"高速テクスチャサンプリング",
        @"disableCopyFilter": @"コピーフィルター無効化",
        @"disableFog": @"フォグ無効化",
        @"widescreenHack": @"ワイドスクリーンハック (16:9)",
        @"dspHle": @"DSP 音声エンジン",
        @"dspHleVal": @"DSP HLE (高速)",
        @"dspLleVal": @"DSP LLE (高精度)",
        @"audioFillGaps": @"音声ストレッチ (Fill Gaps)",
        @"audioVolume": @"内部音量",
        @"audioMuted": @"ミュート",
        @"default100": @"100% (標準)",
        @"unlimited": @"無制限",
        @"hardcoreLocked": @"ロック中 (RA ハードコア)",
        @"restartHint": @"再起動が必要",
        @"footerCore": @"デュアルコアは既定で有効です（RetroAchievements ハードコア時は無効）。デュアルコア、SyncGPU、MMU、DSP の変更はゲーム再起動後に反映されます。",
        @"footerGraphics": @"内部グラフィックスとシェーダーの設定は即時に反映され、次回以降も保持されます。",
        @"footerAudio": @"音量と音声ストレッチは即時反映されます。DSP HLE/LLE の切り替えは再起動が必要です。",
      },
      @"ko": @{
        @"menuTitle": @"Dolphin 내부 설정",
        @"menuSubtitle": @"CPU · 듀얼 코어 · 셰이더 · 오디오",
        @"secStatus": @"활성 엔진 상태",
        @"secCore": @"코어 및 CPU",
        @"secGraphics": @"내부 그래픽 및 셰이더",
        @"secAudio": @"내부 오디오",
        @"secRestart": @"변경 사항 적용",
        @"statusCpu": @"CPU 코어",
        @"statusGfx": @"그래픽 백엔드",
        @"statusVersion": @"Dolphin 버전 및 게임",
        @"dualCoreActive": @"듀얼 코어",
        @"singleCoreActive": @"싱글 코어",
        @"dualCore": @"듀얼 코어 (CPU/GPU 병렬)",
        @"syncGpu": @"GPU 스레드 동기화",
        @"syncOnSkipIdle": @"Skip Idle 동기화",
        @"cpuClock": @"CPU 클럭 오버라이드",
        @"emulationSpeed": @"속도 제한",
        @"fastDiscSpeed": @"빠른 디스크 속도",
        @"mmu": @"MMU (전체 메모리 에뮬레이션)",
        @"shaderMode": @"셰이더 컴파일",
        @"shaderSync": @"동기",
        @"shaderUberExcl": @"전용 우버셰이더",
        @"shaderUberHybrid": @"하이브리드 우버셰이더",
        @"shaderSkip": @"비동기 (그리기 건너뛰기)",
        @"msaa": @"안티앨리어싱 (MSAA)",
        @"ssaa": @"SSAA (슈퍼샘플링)",
        @"gpuTexDecode": @"GPU 텍스처 디코딩",
        @"backendMT": @"백엔드 멀티스레딩",
        @"forceTrueColor": @"24비트 컬러 강제",
        @"pixelLighting": @"픽셀 단위 조명",
        @"copyEfbScaled": @"스케일된 EFB 복사",
        @"immediateXfb": @"즉시 XFB",
        @"skipDupXfbs": @"중복 XFB 건너뛰기",
        @"fastTexSampling": @"빠른 텍스처 샘플링",
        @"disableCopyFilter": @"복사 필터 비활성화",
        @"disableFog": @"안개 비활성화",
        @"widescreenHack": @"와이드스크린 핵 (16:9)",
        @"dspHle": @"DSP 오디오 엔진",
        @"dspHleVal": @"DSP HLE (빠름)",
        @"dspLleVal": @"DSP LLE (정확함)",
        @"audioFillGaps": @"오디오 스트레칭 (Fill Gaps)",
        @"audioVolume": @"내부 볼륨",
        @"audioMuted": @"음소거",
        @"default100": @"100% (기본값)",
        @"unlimited": @"무제한",
        @"hardcoreLocked": @"잠김 (RA 하드코어)",
        @"restartHint": @"재시작 필요",
        @"footerCore": @"듀얼 코어는 기본으로 활성화됩니다(RetroAchievements 하드코어 모드 제외). 듀얼 코어, SyncGPU, MMU, DSP 변경은 게임 재시작 후 적용됩니다.",
        @"footerGraphics": @"내부 그래픽 및 셰이더 설정은 즉시 적용되며 저장됩니다.",
        @"footerAudio": @"볼륨과 오디오 스트레칭은 즉시 적용되며 DSP HLE/LLE 전환은 재시작이 필요합니다.",
      },
      @"zh": @{
        @"menuTitle": @"Dolphin 内部设置",
        @"menuSubtitle": @"CPU · 双核 · 着色器 · 音频",
        @"secStatus": @"当前引擎状态",
        @"secCore": @"核心与 CPU",
        @"secGraphics": @"内部图形与着色器",
        @"secAudio": @"内部音频",
        @"secRestart": @"应用更改",
        @"statusCpu": @"CPU 核心",
        @"statusGfx": @"图形后端",
        @"statusVersion": @"Dolphin 版本与游戏",
        @"dualCoreActive": @"双核模式",
        @"singleCoreActive": @"单核模式",
        @"dualCore": @"双核模式 (CPU/GPU 并行)",
        @"syncGpu": @"同步 GPU 线程",
        @"syncOnSkipIdle": @"跳过空闲时同步",
        @"cpuClock": @"CPU 时钟倍率",
        @"emulationSpeed": @"速度限制",
        @"fastDiscSpeed": @"快速光盘读取",
        @"mmu": @"MMU (完整内存模拟)",
        @"shaderMode": @"着色器编译模式",
        @"shaderSync": @"同步编译",
        @"shaderUberExcl": @"独占超级着色器",
        @"shaderUberHybrid": @"混合超级着色器",
        @"shaderSkip": @"异步编译 (跳过绘制)",
        @"msaa": @"抗锯齿 (MSAA)",
        @"ssaa": @"SSAA (超采样)",
        @"gpuTexDecode": @"GPU 纹理硬件解码",
        @"backendMT": @"后端多线程",
        @"forceTrueColor": @"强制 24 位真彩色",
        @"pixelLighting": @"逐像素光照",
        @"copyEfbScaled": @"按比例缩放 EFB 复制",
        @"immediateXfb": @"即时 XFB 输出",
        @"skipDupXfbs": @"跳过重复 XFB",
        @"fastTexSampling": @"快速纹理采样",
        @"disableCopyFilter": @"禁用复制滤镜",
        @"disableFog": @"禁用雾效",
        @"widescreenHack": @"宽屏补丁 (16:9)",
        @"dspHle": @"DSP 音频引擎",
        @"dspHleVal": @"DSP HLE (快速)",
        @"dspLleVal": @"DSP LLE (精确)",
        @"audioFillGaps": @"音频拉伸 (Fill Gaps)",
        @"audioVolume": @"内部音量",
        @"audioMuted": @"静音",
        @"default100": @"100% (默认)",
        @"unlimited": @"无限制",
        @"hardcoreLocked": @"已锁定 (RA 硬核模式)",
        @"restartHint": @"需要重启游戏",
        @"footerCore": @"双核模式默认开启（RetroAchievements 硬核模式除外）。修改双核、SyncGPU、MMU 或 DSP 需重启游戏生效。",
        @"footerGraphics": @"内部图形与着色器设置会立即生效并保存。",
        @"footerAudio": @"音量与音频拉伸立即生效；切换 DSP HLE/LLE 需要重启游戏。",
      },
      @"zh_Hant": @{
        @"menuTitle": @"Dolphin 內部設定",
        @"menuSubtitle": @"CPU · 雙核心 · 著色器 · 音訊",
        @"secStatus": @"目前引擎狀態",
        @"secCore": @"核心與 CPU",
        @"secGraphics": @"內部圖形與著色器",
        @"secAudio": @"內部音訊",
        @"secRestart": @"套用變更",
        @"statusCpu": @"CPU 核心",
        @"statusGfx": @"圖形後端",
        @"statusVersion": @"Dolphin 版本與遊戲",
        @"dualCoreActive": @"雙核心模式",
        @"singleCoreActive": @"單核心模式",
        @"dualCore": @"雙核心模式 (CPU/GPU 並行)",
        @"syncGpu": @"同步 GPU 執行緒",
        @"syncOnSkipIdle": @"跳過閒置時同步",
        @"cpuClock": @"CPU 時脈倍率",
        @"emulationSpeed": @"速度限制",
        @"fastDiscSpeed": @"快速光碟讀取",
        @"mmu": @"MMU (完整記憶體模擬)",
        @"shaderMode": @"著色器編譯模式",
        @"shaderSync": @"同步編譯",
        @"shaderUberExcl": @"獨佔超級著色器",
        @"shaderUberHybrid": @"混合超級著色器",
        @"shaderSkip": @"非同步編譯 (跳過繪製)",
        @"msaa": @"反鋸齒 (MSAA)",
        @"ssaa": @"SSAA (超取樣)",
        @"gpuTexDecode": @"GPU 材質硬體解碼",
        @"backendMT": @"後端多執行緒",
        @"forceTrueColor": @"強制 24 位元全彩",
        @"pixelLighting": @"逐像素光照",
        @"copyEfbScaled": @"按比例縮放 EFB 複製",
        @"immediateXfb": @"即時 XFB 輸出",
        @"skipDupXfbs": @"跳過重複 XFB",
        @"fastTexSampling": @"快速材質取樣",
        @"disableCopyFilter": @"停用複製濾鏡",
        @"disableFog": @"停用霧效",
        @"widescreenHack": @"寬螢幕修補 (16:9)",
        @"dspHle": @"DSP 音訊引擎",
        @"dspHleVal": @"DSP HLE (快速)",
        @"dspLleVal": @"DSP LLE (精確)",
        @"audioFillGaps": @"音訊拉伸 (Fill Gaps)",
        @"audioVolume": @"內部音量",
        @"audioMuted": @"靜音",
        @"default100": @"100% (預設)",
        @"unlimited": @"無限制",
        @"hardcoreLocked": @"已鎖定 (RA 硬核模式)",
        @"restartHint": @"需要重啟遊戲",
        @"footerCore": @"雙核心模式預設開啟（RetroAchievements 硬核模式除外）。變更雙核心、SyncGPU、MMU 或 DSP 需重啟遊戲後生效。",
        @"footerGraphics": @"內部圖形與著色器設定會立即套用並儲存。",
        @"footerAudio": @"音量與音訊拉伸會即時生效；切換 DSP HLE/LLE 需要重啟遊戲。",
      },
    };
  });
  NSString* lang = locale.length ? [locale stringByReplacingOccurrencesOfString:@"-" withString:@"_"] : @"en";
  NSDictionary* dict = table[lang] ?: table[[lang componentsSeparatedByString:@"_"].firstObject ?: @"en"] ?: table[@"en"];
  return dict[key] ?: table[@"en"][key] ?: key;
}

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
        @"cardTitle": @"Visual controller mapper (Xbox / GC / Wii)",
        @"cardSubtitle": @"Tap any button on the Xbox Series X controller to assign an action · Classic list below",
        @"navXbox": @"Xbox Series X Controller",
        @"navGC": @"GameCube Controller",
        @"navWii": @"Wii Remote & Nunchuk",
        @"navClassic": @"Wii Classic Controller",
        @"viewConsole": @"Console view",
        @"viewXbox": @"Xbox view",
        @"legacyList": @"Classic list",
        @"segGC": @"GameCube",
        @"segWii": @"Wii Remote",
        @"extPrefix": @"Extension",
        @"playerPrefix": @"P",
        @"tapHint": @"Tap a button on the controller to change its binding",
        @"xboxTapHint": @"Tap an Xbox button to assign a Wii / GC action · Press your gamepad to test live",
        @"mkwDriftTip": @"Mario Kart Wii: choose \"Drift: Manual\" after selecting your kart to hop & earn mini-turbos (\"Automatic\" disables drift).",
        @"assignActionPrompt": @"Choose the Wii / GameCube action for this Xbox button",
        @"assignClusterPrompt": @"Choose what this Xbox stick or D-Pad controls",
        @"unbindXboxButton": @"Unbind this button",
        @"actAccel": @"Accelerate",
        @"actDriftBrake": @"Hop / Drift / Brake",
        @"actDrift": @"Hop / Drift",
        @"actBrake": @"Brake",
        @"actItem": @"Use / Hold item",
        @"actRearView": @"Look behind",
        @"actTrickShake": @"Trick / Wheelie / Shake",
        @"actTrickUp": @"Trick / Wheelie (Up)",
        @"actPause": @"Pause",
        @"actSteer": @"Steer",
        @"actPointer": @"IR Pointer",
        @"shortDrift": @"Drift",
        @"shortAccel": @"Gas",
        @"shortItem": @"Item",
        @"shortRear": @"Rear",
        @"shortBrake": @"Brake",
        @"shortTrick": @"Trick",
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
        @"portOff": @"Port off (no controller)",
        @"portNoneChoice": @"None (disable port)",
        @"assignDeviceFirst": @"Assign a physical controller to this player first.",
        @"chooseController": @"Choose controller",
        @"touchscreenShort": @"Touchscreen",
      },
      @"fr": @{
        @"cardTitle": @"Manette visuelle (Xbox / GC / Wii)",
        @"cardSubtitle": @"Touchez une touche sur la manette Xbox Series X pour lui attribuer une action · Liste de secours ci-dessous",
        @"navXbox": @"Manette Xbox Series X",
        @"navGC": @"Manette GameCube",
        @"navWii": @"Wiimote & Nunchuk",
        @"navClassic": @"Manette Classique Wii",
        @"viewConsole": @"Vue console",
        @"viewXbox": @"Vue Xbox",
        @"legacyList": @"Liste classique",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Extension",
        @"playerPrefix": @"J",
        @"tapHint": @"Touchez un bouton sur la manette pour modifier sa touche",
        @"xboxTapHint": @"Touchez une touche Xbox pour lui attribuer une action · Appuyez sur votre manette pour tester en direct",
        @"mkwDriftTip": @"Mario Kart Wii : choisissez « Dérapage : Manuel » après le choix du kart pour sauter et faire des mini-turbos (« Automatique » freine uniquement).",
        @"assignActionPrompt": @"Choisissez l’action Wii / GameCube à attribuer à cette touche Xbox",
        @"assignClusterPrompt": @"Choisissez ce que contrôle ce stick ou cette croix Xbox",
        @"unbindXboxButton": @"Libérer cette touche",
        @"actAccel": @"Accélérer",
        @"actDriftBrake": @"Sauter / Déraper / Freiner",
        @"actDrift": @"Sauter / Déraper",
        @"actBrake": @"Freiner",
        @"actItem": @"Utiliser un objet",
        @"actRearView": @"Regarder derrière",
        @"actTrickShake": @"Figure / Wheelie / Secouer",
        @"actTrickUp": @"Figure / Wheelie (Haut)",
        @"actPause": @"Pause",
        @"actSteer": @"Direction",
        @"actPointer": @"Pointeur IR",
        @"shortDrift": @"Déraper",
        @"shortAccel": @"Accél.",
        @"shortItem": @"Objet",
        @"shortRear": @"Arrière",
        @"shortBrake": @"Frein",
        @"shortTrick": @"Figure",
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
        @"portOff": @"Port désactivé (aucune manette)",
        @"portNoneChoice": @"Aucune (désactiver le port)",
        @"assignDeviceFirst": @"Attribuez d’abord une manette physique à ce joueur.",
        @"chooseController": @"Choisir la manette",
        @"touchscreenShort": @"Tactile",
      },
      @"de": @{
        @"cardTitle": @"Visueller Controller-Mapper (Xbox / GC / Wii)",
        @"cardSubtitle": @"Tippe auf eine Taste am Xbox Series X-Controller · Klassische Liste bleibt unten",
        @"navXbox": @"Xbox Series X-Controller",
        @"navGC": @"GameCube-Controller",
        @"navWii": @"Wii-Fernbedienung & Nunchuk",
        @"navClassic": @"Wii Classic Controller",
        @"viewConsole": @"Konsolenansicht",
        @"viewXbox": @"Xbox-Ansicht",
        @"legacyList": @"Klassische Liste",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Erweiterung",
        @"playerPrefix": @"S",
        @"tapHint": @"Tippe auf eine Taste am Controller, um sie neu zu belegen",
        @"xboxTapHint": @"Tippe auf eine Xbox-Taste für eine Wii/GC-Aktion · Zum Testen Taste drücken",
        @"mkwDriftTip": @"Mario Kart Wii: Wähle nach dem Kart „Driften: Manuell“ für Sprünge & Mini-Turbos („Automatisch“ bremst nur).",
        @"assignActionPrompt": @"Wähle die Wii-/GameCube-Aktion für diese Xbox-Taste",
        @"assignClusterPrompt": @"Wähle die Funktion für diesen Stick / dieses Steuerkreuz",
        @"unbindXboxButton": @"Taste freigeben",
        @"actAccel": @"Beschleunigen",
        @"actDriftBrake": @"Springen / Driften / Bremsen",
        @"actDrift": @"Springen / Driften",
        @"actBrake": @"Bremsen",
        @"actItem": @"Item einsetzen",
        @"actRearView": @"Nach hinten schauen",
        @"actTrickShake": @"Stunt / Wheelie / Schütteln",
        @"actTrickUp": @"Stunt / Wheelie (Hoch)",
        @"actPause": @"Pause",
        @"actSteer": @"Lenken",
        @"actPointer": @"IR-Zeiger",
        @"shortDrift": @"Driften",
        @"shortAccel": @"Gas",
        @"shortItem": @"Item",
        @"shortRear": @"Hinten",
        @"shortBrake": @"Bremse",
        @"shortTrick": @"Stunt",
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
        @"portOff": @"Port aus (kein Controller)",
        @"portNoneChoice": @"Keiner (Port deaktivieren)",
        @"assignDeviceFirst": @"Weise diesem Spieler zuerst einen physischen Controller zu.",
        @"chooseController": @"Controller wählen",
        @"touchscreenShort": @"Touchscreen",
      },
      @"es": @{
        @"cardTitle": @"Mando visual (Xbox / GC / Wii)",
        @"cardSubtitle": @"Toca un botón del mando Xbox Series X para asignar una acción · Lista clásica abajo",
        @"navXbox": @"Mando Xbox Series X",
        @"navGC": @"Mando GameCube",
        @"navWii": @"Mando de Wii y Nunchuk",
        @"navClassic": @"Mando Clásico de Wii",
        @"viewConsole": @"Vista consola",
        @"viewXbox": @"Vista Xbox",
        @"legacyList": @"Lista clásica",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Extensión",
        @"playerPrefix": @"J",
        @"tapHint": @"Toca cualquier botón del mando para cambiar su asignación",
        @"xboxTapHint": @"Toca un botón Xbox para asignar una acción Wii / GC · Pulsa tu mando para probar",
        @"mkwDriftTip": @"Mario Kart Wii: elige «Derrape: Manual» tras elegir kart para saltar y hacer miniturbos («Automático» solo frena).",
        @"assignActionPrompt": @"Elige la acción de Wii / GameCube para este botón Xbox",
        @"assignClusterPrompt": @"Elige qué controla este stick o cruceta Xbox",
        @"unbindXboxButton": @"Liberar botón",
        @"actAccel": @"Acelerar",
        @"actDriftBrake": @"Saltar / Derrapar / Frenar",
        @"actDrift": @"Saltar / Derrapar",
        @"actBrake": @"Frenar",
        @"actItem": @"Usar objeto",
        @"actRearView": @"Mirar atrás",
        @"actTrickShake": @"Pirueta / Caballito / Agitar",
        @"actTrickUp": @"Pirueta / Caballito (Arriba)",
        @"actPause": @"Pausa",
        @"actSteer": @"Dirección",
        @"actPointer": @"Puntero IR",
        @"shortDrift": @"Derrape",
        @"shortAccel": @"Gas",
        @"shortItem": @"Objeto",
        @"shortRear": @"Atrás",
        @"shortBrake": @"Freno",
        @"shortTrick": @"Pirueta",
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
        @"portOff": @"Puerto desactivado (sin mando)",
        @"portNoneChoice": @"Ninguno (desactivar puerto)",
        @"assignDeviceFirst": @"Asigna primero un mando físico a este jugador.",
        @"chooseController": @"Elegir mando",
        @"touchscreenShort": @"Táctil",
      },
      @"it": @{
        @"cardTitle": @"Controller visivo (Xbox / GC / Wii)",
        @"cardSubtitle": @"Tocca un tasto sul controller Xbox Series X per assegnare un’azione · Lista classica sotto",
        @"navXbox": @"Controller Xbox Series X",
        @"navGC": @"Controller GameCube",
        @"navWii": @"Telecomando Wii e Nunchuk",
        @"navClassic": @"Controller Classico Wii",
        @"viewConsole": @"Vista console",
        @"viewXbox": @"Vista Xbox",
        @"legacyList": @"Lista classica",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Estensione",
        @"playerPrefix": @"G",
        @"tapHint": @"Tocca un pulsante sul controller per cambiarne il comando",
        @"xboxTapHint": @"Tocca un tasto Xbox per assegnare un’azione Wii / GC · Premi il pad per testare",
        @"mkwDriftTip": @"Mario Kart Wii: scegli «Derapata: Manuale» dopo il kart per saltare e fare miniturbo («Automatica» frena solo).",
        @"assignActionPrompt": @"Scegli l’azione Wii / GameCube per questo tasto Xbox",
        @"assignClusterPrompt": @"Scegli cosa controlla questo stick o croce Xbox",
        @"unbindXboxButton": @"Libera questo tasto",
        @"actAccel": @"Accelera",
        @"actDriftBrake": @"Salta / Derapa / Frena",
        @"actDrift": @"Salta / Derapa",
        @"actBrake": @"Frena",
        @"actItem": @"Usa oggetto",
        @"actRearView": @"Guarda indietro",
        @"actTrickShake": @"Acrobazia / Impennata / Scuoti",
        @"actTrickUp": @"Acrobazia / Impennata (Su)",
        @"actPause": @"Pausa",
        @"actSteer": @"Sterzo",
        @"actPointer": @"Puntatore IR",
        @"shortDrift": @"Derapa",
        @"shortAccel": @"Gas",
        @"shortItem": @"Oggetto",
        @"shortRear": @"Dietro",
        @"shortBrake": @"Freno",
        @"shortTrick": @"Salto",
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
        @"portOff": @"Porta disattivata (nessun controller)",
        @"portNoneChoice": @"Nessuno (disattiva porta)",
        @"assignDeviceFirst": @"Assegna prima un controller fisico a questo giocatore.",
        @"chooseController": @"Scegli controller",
        @"touchscreenShort": @"Touch",
      },
      @"pt": @{
        @"cardTitle": @"Controle visual (Xbox / GC / Wii)",
        @"cardSubtitle": @"Toque em um botão do controle Xbox Series X para atribuir uma ação · Lista clássica abaixo",
        @"navXbox": @"Controle Xbox Series X",
        @"navGC": @"Controle GameCube",
        @"navWii": @"Wii Remote e Nunchuk",
        @"navClassic": @"Controle Clássico Wii",
        @"viewConsole": @"Vista console",
        @"viewXbox": @"Vista Xbox",
        @"legacyList": @"Lista clássica",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Extensão",
        @"playerPrefix": @"J",
        @"tapHint": @"Toque em qualquer botão do controle para mudar a tecla",
        @"xboxTapHint": @"Toque em um botão Xbox para atribuir uma ação Wii / GC · Pressione para testar",
        @"mkwDriftTip": @"Mario Kart Wii: escolha «Derrapagem: Manual» após o kart para pular e fazer miniturbos («Automático» só freia).",
        @"assignActionPrompt": @"Escolha a ação Wii / GameCube para este botão Xbox",
        @"assignClusterPrompt": @"Escolha o que este stick ou direcional controla",
        @"unbindXboxButton": @"Liberar botão",
        @"actAccel": @"Acelerar",
        @"actDriftBrake": @"Pular / Derrapar / Frear",
        @"actDrift": @"Pular / Derrapar",
        @"actBrake": @"Frear",
        @"actItem": @"Usar item",
        @"actRearView": @"Olhar para trás",
        @"actTrickShake": @"Manobra / Empinar / Sacudir",
        @"actTrickUp": @"Manobra / Empinar (Cima)",
        @"actPause": @"Pausa",
        @"actSteer": @"Direção",
        @"actPointer": @"Ponteiro IR",
        @"shortDrift": @"Drift",
        @"shortAccel": @"Gas",
        @"shortItem": @"Item",
        @"shortRear": @"Trás",
        @"shortBrake": @"Freio",
        @"shortTrick": @"Manob.",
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
        @"portOff": @"Porta desativada (sem controle)",
        @"portNoneChoice": @"Nenhum (desativar porta)",
        @"assignDeviceFirst": @"Atribua primeiro um controle físico a este jogador.",
        @"chooseController": @"Escolher controle",
        @"touchscreenShort": @"Toque",
      },
      @"ru": @{
        @"cardTitle": @"Визуальный контроллер (Xbox / GC / Wii)",
        @"cardSubtitle": @"Нажмите кнопку на Xbox Series X для назначения действия · Обычный список ниже",
        @"navXbox": @"Геймпад Xbox Series X",
        @"navGC": @"Контроллер GameCube",
        @"navWii": @"Wii Remote и Nunchuk",
        @"navClassic": @"Wii Classic Controller",
        @"viewConsole": @"Вид консоли",
        @"viewXbox": @"Вид Xbox",
        @"legacyList": @"Обычный список",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Модуль",
        @"playerPrefix": @"И",
        @"tapHint": @"Нажмите на кнопку на схеме контроллера для переназначения",
        @"xboxTapHint": @"Нажмите кнопку Xbox для действия Wii / GC · Нажмите на геймпаде для проверки",
        @"mkwDriftTip": @"Mario Kart Wii: выберите «Дрифт: Вручную» (Manual) после выбора карта для прыжка и мини-турбо.",
        @"assignActionPrompt": @"Выберите действие Wii / GameCube для этой кнопки Xbox",
        @"assignClusterPrompt": @"Выберите назначение стика или крестовины",
        @"unbindXboxButton": @"Освободить кнопку",
        @"actAccel": @"Газ",
        @"actDriftBrake": @"Прыжок / Дрифт / Тормоз",
        @"actDrift": @"Прыжок / Дрифт",
        @"actBrake": @"Тормоз",
        @"actItem": @"Предмет",
        @"actRearView": @"Взгляд назад",
        @"actTrickShake": @"Трюк / Вилли / Встряхнуть",
        @"actTrickUp": @"Трюк / Вилли (Вверх)",
        @"actPause": @"Пауза",
        @"actSteer": @"Поворот",
        @"actPointer": @"ИК-указатель",
        @"shortDrift": @"Дрифт",
        @"shortAccel": @"Газ",
        @"shortItem": @"Предм.",
        @"shortRear": @"Назад",
        @"shortBrake": @"Торм.",
        @"shortTrick": @"Трюк",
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
        @"portOff": @"Порт выкл. (нет геймпада)",
        @"portNoneChoice": @"Нет (выключить порт)",
        @"assignDeviceFirst": @"Сначала назначьте физический геймпад этому игроку.",
        @"chooseController": @"Выбрать геймпад",
        @"touchscreenShort": @"Сенсор",
      },
      @"id": @{
        @"cardTitle": @"Pemeta kontroler visual (Xbox / GC / Wii)",
        @"cardSubtitle": @"Ketuk tombol Xbox Series X untuk menetapkan aksi · Daftar klasik di bawah",
        @"navXbox": @"Kontroler Xbox Series X",
        @"navGC": @"Kontroler GameCube",
        @"navWii": @"Wii Remote & Nunchuk",
        @"navClassic": @"Wii Classic Controller",
        @"viewConsole": @"Tampilan konsol",
        @"viewXbox": @"Tampilan Xbox",
        @"legacyList": @"Daftar klasik",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"Ekstensi",
        @"playerPrefix": @"P",
        @"tapHint": @"Ketuk tombol pada gambar kontroler untuk mengubah tombol",
        @"xboxTapHint": @"Ketuk tombol Xbox untuk menetapkan aksi Wii / GC · Tekan kontroler untuk tes langsung",
        @"mkwDriftTip": @"Mario Kart Wii: pilih \"Drift: Manual\" setelah pilih kart untuk lompat & mini-turbo (\"Otomatis\" hanya mengerem).",
        @"assignActionPrompt": @"Pilih aksi Wii / GameCube untuk tombol Xbox ini",
        @"assignClusterPrompt": @"Pilih fungsi stik atau D-Pad Xbox ini",
        @"unbindXboxButton": @"Lepaskan tombol ini",
        @"actAccel": @"Gas",
        @"actDriftBrake": @"Lompat / Drift / Rem",
        @"actDrift": @"Lompat / Drift",
        @"actBrake": @"Rem",
        @"actItem": @"Gunakan item",
        @"actRearView": @"Lihat belakang",
        @"actTrickShake": @"Trik / Wheelie / Goyangkan",
        @"actTrickUp": @"Trik / Wheelie (Atas)",
        @"actPause": @"Jeda",
        @"actSteer": @"Kemudi",
        @"actPointer": @"Pointer IR",
        @"shortDrift": @"Drift",
        @"shortAccel": @"Gas",
        @"shortItem": @"Item",
        @"shortRear": @"Blkng",
        @"shortBrake": @"Rem",
        @"shortTrick": @"Trik",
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
        @"portOff": @"Port mati (tanpa kontroler)",
        @"portNoneChoice": @"Tidak ada (matikan port)",
        @"assignDeviceFirst": @"Tetapkan kontroler fisik untuk pemain ini terlebih dahulu.",
        @"chooseController": @"Pilih kontroler",
        @"touchscreenShort": @"Sentuh",
      },
      @"ja": @{
        @"cardTitle": @"ビジュアルコントローラ設定 (Xbox / GC / Wii)",
        @"cardSubtitle": @"Xbox Series X コントローラのボタンをタップして割り当て · 従来リストは下",
        @"navXbox": @"Xbox Series X コントローラ",
        @"navGC": @"ゲームキューブ コントローラ",
        @"navWii": @"Wiiリモコン & ヌンチャク",
        @"navClassic": @"クラシックコントローラ",
        @"viewConsole": @"本体表示",
        @"viewXbox": @"Xbox表示",
        @"legacyList": @"従来リスト",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"拡張",
        @"playerPrefix": @"P",
        @"tapHint": @"コントローラ上のボタンをタップして割り当てを変更",
        @"xboxTapHint": @"XboxボタンをタップしてWii/GC操作を割り当て · 押すとリアルタイム確認",
        @"mkwDriftTip": @"マリオカートWii：カート選択後に「ドリフト：マニュアル」を選ぶとジャンプ＆ミニターボが使えます（オートはブレーキのみ）。",
        @"assignActionPrompt": @"このXboxボタンに割り当てるWii / GC操作を選択",
        @"assignClusterPrompt": @"このスティック／十字キーの割り当てを選択",
        @"unbindXboxButton": @"割り当てを解除",
        @"actAccel": @"アクセル",
        @"actDriftBrake": @"ジャンプ / ドリフト / ブレーキ",
        @"actDrift": @"ジャンプ / ドリフト",
        @"actBrake": @"ブレーキ",
        @"actItem": @"アイテム",
        @"actRearView": @"後ろを見る",
        @"actTrickShake": @"アクション / ウィリー / 振る",
        @"actTrickUp": @"アクション / ウィリー（上）",
        @"actPause": @"ポーズ",
        @"actSteer": @"ハンドル",
        @"actPointer": @"IRポインター",
        @"shortDrift": @"ドリフト",
        @"shortAccel": @"加速",
        @"shortItem": @"アイテム",
        @"shortRear": @"後方",
        @"shortBrake": @"ブレーキ",
        @"shortTrick": @"ジャンプ",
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
        @"portOff": @"ポート無効（コントローラなし）",
        @"portNoneChoice": @"なし（ポートを無効化）",
        @"assignDeviceFirst": @"先にこのプレイヤーへ物理コントローラを割り当ててください。",
        @"chooseController": @"コントローラを選択",
        @"touchscreenShort": @"タッチ",
      },
      @"ko": @{
        @"cardTitle": @"비주얼 컨트롤러 설정 (Xbox / GC / Wii)",
        @"cardSubtitle": @"Xbox Series X 컨트롤러 버튼을 탭해 동작 지정 · 기존 목록은 아래에 유지",
        @"navXbox": @"Xbox Series X 컨트롤러",
        @"navGC": @"게임큐브 컨트롤러",
        @"navWii": @"Wii 리모컨 & 눈차크",
        @"navClassic": @"Wii 클래식 컨트롤러",
        @"viewConsole": @"콘솔 보기",
        @"viewXbox": @"Xbox 보기",
        @"legacyList": @"기존 목록",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"확장",
        @"playerPrefix": @"P",
        @"tapHint": @"컨트롤러 그림에서 버튼을 탭해 키를 변경하세요",
        @"xboxTapHint": @"Xbox 버튼을 탭해 Wii / GC 동작 지정 · 컨트롤러를 눌러 실시간 테스트",
        @"mkwDriftTip": @"마리오 카트 Wii: 카트 선택 후 「드리프트: 수동(Manual)」을 선택해야 점프와 미니 터보가 작동합니다.",
        @"assignActionPrompt": @"이 Xbox 버튼에 지정할 Wii / GC 동작 선택",
        @"assignClusterPrompt": @"이 스틱 또는 방향키가 제어할 항목 선택",
        @"unbindXboxButton": @"버튼 지정 해제",
        @"actAccel": @"가속",
        @"actDriftBrake": @"점프 / 드리프트 / 브레이크",
        @"actDrift": @"점프 / 드리프트",
        @"actBrake": @"브레이크",
        @"actItem": @"아이템 사용",
        @"actRearView": @"뒤 보기",
        @"actTrickShake": @"점프 액션 / 윌리 / 흔들기",
        @"actTrickUp": @"점프 액션 / 윌리 (위)",
        @"actPause": @"일시정지",
        @"actSteer": @"조향",
        @"actPointer": @"IR 포인터",
        @"shortDrift": @"드리프트",
        @"shortAccel": @"가속",
        @"shortItem": @"아이템",
        @"shortRear": @"후방",
        @"shortBrake": @"브레이크",
        @"shortTrick": @"액션",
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
        @"portOff": @"포트 꺼짐 (컨트롤러 없음)",
        @"portNoneChoice": @"없음 (포트 끄기)",
        @"assignDeviceFirst": @"먼저 이 플레이어에 물리 컨트롤러를 지정하세요.",
        @"chooseController": @"컨트롤러 선택",
        @"touchscreenShort": @"터치",
      },
      @"zh": @{
        @"cardTitle": @"可视化手柄映射 (Xbox / GC / Wii)",
        @"cardSubtitle": @"点击 Xbox Series X 手柄按键分配动作 · 下方保留传统列表",
        @"navXbox": @"Xbox Series X 手柄",
        @"navGC": @"GameCube 手柄",
        @"navWii": @"Wii 遥控器与双节棍",
        @"navClassic": @"Wii 经典手柄",
        @"viewConsole": @"主机视图",
        @"viewXbox": @"Xbox 视图",
        @"legacyList": @"传统列表",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"扩展",
        @"playerPrefix": @"P",
        @"tapHint": @"点击手柄图上的任意按键修改映射",
        @"xboxTapHint": @"点击 Xbox 按键分配 Wii / GC 动作 · 按下手柄按键可实时高亮测试",
        @"mkwDriftTip": @"马力欧卡丁车 Wii：选车后请选择「手动漂移（Manual）」才能起跳并触发迷你涡轮（「自动」仅刹车）。",
        @"assignActionPrompt": @"选择要分配给此 Xbox 按键的 Wii / GC 动作",
        @"assignClusterPrompt": @"选择此摇杆或十字键控制的项目",
        @"unbindXboxButton": @"清除此按键绑定",
        @"actAccel": @"加速",
        @"actDriftBrake": @"起跳 / 漂移 / 刹车",
        @"actDrift": @"起跳 / 漂移",
        @"actBrake": @"刹车",
        @"actItem": @"使用道具",
        @"actRearView": @"向后看",
        @"actTrickShake": @"特技 / 翘头 / 摇动",
        @"actTrickUp": @"特技 / 翘头（上）",
        @"actPause": @"暂停",
        @"actSteer": @"转向",
        @"actPointer": @"红外指针",
        @"shortDrift": @"漂移",
        @"shortAccel": @"加速",
        @"shortItem": @"道具",
        @"shortRear": @"后视",
        @"shortBrake": @"刹车",
        @"shortTrick": @"特技",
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
        @"portOff": @"端口已关闭（无手柄）",
        @"portNoneChoice": @"无（关闭端口）",
        @"assignDeviceFirst": @"请先为此玩家分配实体手柄。",
        @"chooseController": @"选择手柄",
        @"touchscreenShort": @"触屏",
      },
      @"zh_Hant": @{
        @"cardTitle": @"視覺化手把對應 (Xbox / GC / Wii)",
        @"cardSubtitle": @"點擊 Xbox Series X 手把按鍵指派動作 · 下方保留傳統列表",
        @"navXbox": @"Xbox Series X 控制器",
        @"navGC": @"GameCube 控制器",
        @"navWii": @"Wii 遙控器與雙節棍",
        @"navClassic": @"Wii 經典控制器",
        @"viewConsole": @"主機檢視",
        @"viewXbox": @"Xbox 檢視",
        @"legacyList": @"傳統列表",
        @"segGC": @"GameCube",
        @"segWii": @"Wii",
        @"extPrefix": @"擴充",
        @"playerPrefix": @"P",
        @"tapHint": @"點擊手把圖上的任意按鍵修改對應",
        @"xboxTapHint": @"點擊 Xbox 按鍵指派 Wii / GC 動作 · 按下手把按鍵可即時高亮測試",
        @"mkwDriftTip": @"瑪利歐賽車 Wii：選車後請選擇「手動甩尾（Manual）」才能跳躍並觸發迷你渦輪（「自動」僅煞車）。",
        @"assignActionPrompt": @"選擇要指派給此 Xbox 按鍵的 Wii / GC 動作",
        @"assignClusterPrompt": @"選擇此搖桿或十字鍵控制的項目",
        @"unbindXboxButton": @"清除此按鍵設定",
        @"actAccel": @"加速",
        @"actDriftBrake": @"跳躍 / 甩尾 / 煞車",
        @"actDrift": @"跳躍 / 甩尾",
        @"actBrake": @"煞車",
        @"actItem": @"使用道具",
        @"actRearView": @"向後看",
        @"actTrickShake": @"特技 / 翹頭 / 搖動",
        @"actTrickUp": @"特技 / 翹頭（上）",
        @"actPause": @"暫停",
        @"actSteer": @"轉向",
        @"actPointer": @"紅外線指標",
        @"shortDrift": @"甩尾",
        @"shortAccel": @"加速",
        @"shortItem": @"道具",
        @"shortRear": @"後視",
        @"shortBrake": @"煞車",
        @"shortTrick": @"特技",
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
        @"portOff": @"連接埠關閉（無控制器）",
        @"portNoneChoice": @"無（關閉連接埠）",
        @"assignDeviceFirst": @"請先為此玩家指派實體控制器。",
        @"chooseController": @"選擇控制器",
        @"touchscreenShort": @"觸控",
      },
    };
  });
  NSString* lang = locale.length ? locale : @"en";
  NSDictionary* dict = table[lang] ?: table[[lang componentsSeparatedByString:@"_"].firstObject ?: @"en"] ?: table[@"en"];
  return dict[key] ?: table[@"en"][key] ?: key;
}

static NSString* DOLFriendlyDeviceName(NSString* _Nullable qualifier,
                                       NSArray* _Nullable devices,
                                       NSString* _Nullable locale) {
  if (![qualifier isKindOfClass:NSString.class] || !qualifier.length) {
    return DOLVisualMapperText(@"portOff", locale);
  }
  if ([qualifier isEqual:@"iOS/0/Touchscreen"] || [qualifier isEqual:@"iOS/4/Touchscreen"]) {
    return DOLVisualMapperText(@"touchscreenShort", locale);
  }
  if (![qualifier hasPrefix:@"MFi/"]) return qualifier;
  NSArray<NSString*>* parts = [qualifier componentsSeparatedByString:@"/"];
  if (parts.count < 3) return qualifier;
  const NSInteger devId = [parts[1] integerValue];
  NSString* vendor = [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)] componentsJoinedByString:@"/"];
  NSInteger sameVendorCount = 0;
  if ([devices isKindOfClass:NSArray.class]) {
    for (id item in devices) {
      if (![item isKindOfClass:NSDictionary.class]) continue;
      NSString* name = item[@"name"];
      if (![name isKindOfClass:NSString.class] || ![name hasPrefix:@"MFi/"]) continue;
      NSArray<NSString*>* op = [name componentsSeparatedByString:@"/"];
      if (op.count >= 3) {
        NSString* ov = [[op subarrayWithRange:NSMakeRange(2, op.count - 2)] componentsJoinedByString:@"/"];
        if ([ov isEqualToString:vendor]) ++sameVendorCount;
      }
    }
  }
  if (sameVendorCount > 1 || devId > 0) {
    return [NSString stringWithFormat:@"%@ #%ld", vendor, (long)(devId + 1)];
  }
  return vendor;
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
  DOLVisualControllerStyleXboxSeriesX = 3,
};

@interface DOLVisualHotspotSpec : NSObject
@property(nonatomic, copy) NSString* title;
@property(nonatomic, copy) NSString* badge;
@property(nonatomic, copy) NSString* identifier;
@property(nonatomic, copy) NSArray<NSString*>* controlIds; // 1 for single button, 4 for Up/Down/Left/Right
@property(nonatomic, copy, nullable) NSString* physicalInputName; // Xbox Series X mode: MFi input e.g. @"R Trigger"
@property(nonatomic, copy, nullable) NSArray<NSString*>* physicalClusterInputs; // Xbox Series X mode: 4 MFi inputs Up/Down/Left/Right
@property(nonatomic, assign) CGRect normalizedRect;
@property(nonatomic, strong) UIColor* fillColor;
@property(nonatomic, strong) UIColor* accentColor;
@property(nonatomic, assign) BOOL circular;
@end

@implementation DOLVisualHotspotSpec
@end

@interface DOLControllerCanvasView : UIView
@property(nonatomic, assign) DOLVisualControllerStyle style;
@property(nonatomic, assign) NSInteger playerSlot;
@property(nonatomic, copy) NSArray<DOLVisualHotspotSpec*>* hotspots;
@property(nonatomic, copy) void (^onTapHotspot)(DOLVisualHotspotSpec* spec);
- (void)updateHighlightedInputs:(NSSet<NSString*>*)pressedInputs;
@end

@implementation DOLControllerCanvasView {
  NSMutableArray<UIButton*>* _buttons;
  NSSet<NSString*>* _lastHighlighted;
}

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    _buttons = [NSMutableArray array];
    _lastHighlighted = [NSSet set];
  }
  return self;
}

- (CGRect)canvasDrawRect {
  const CGFloat pad = 10.0;
  CGRect inset = CGRectInset(self.bounds, pad, pad);
  if (inset.size.width <= 1 || inset.size.height <= 1) return self.bounds;
  const CGFloat targetAspect =
      self.style == DOLVisualControllerStyleXboxSeriesX ? 1.62 :
      (self.style == DOLVisualControllerStyleWiiClassic ? 1.85 :
      (self.style == DOLVisualControllerStyleWiiNunchuk ? 1.72 : 1.50));
  CGFloat w = inset.size.width;
  CGFloat h = w / targetAspect;
  if (h > inset.size.height) {
    h = inset.size.height;
    w = h * targetAspect;
  }
  return CGRectMake(CGRectGetMidX(inset) - w * 0.5, CGRectGetMidY(inset) - h * 0.5, w, h);
}

- (void)updateHighlightedInputs:(NSSet<NSString*>*)pressedInputs {
  NSSet<NSString*>* safe = pressedInputs ?: [NSSet set];
  if ([safe isEqualToSet:_lastHighlighted]) return;
  _lastHighlighted = [safe copy];
  UIColor* liveGreen = [UIColor colorWithRed:0.18 green:0.92 blue:0.42 alpha:1.0];
  for (NSUInteger idx = 0; idx < _buttons.count && idx < _hotspots.count; ++idx) {
    DOLVisualHotspotSpec* spec = _hotspots[idx];
    UIButton* btn = _buttons[idx];
    BOOL active = NO;
    if (spec.physicalInputName.length && [safe containsObject:spec.physicalInputName]) {
      active = YES;
    } else if (spec.physicalClusterInputs.count) {
      for (NSString* inName in spec.physicalClusterInputs) {
        if ([safe containsObject:inName]) { active = YES; break; }
      }
    }
    btn.layer.borderColor = active ? liveGreen.CGColor
                                   : [spec.accentColor colorWithAlphaComponent:0.95].CGColor;
    btn.layer.borderWidth = active ? 3.0 : 1.5;
    btn.transform = active ? CGAffineTransformMakeScale(1.05, 1.05) : CGAffineTransformIdentity;
  }
}

- (void)setStyle:(DOLVisualControllerStyle)style {
  _style = style;
  [self setNeedsDisplay];
  [self setNeedsLayout];
}

- (void)setHotspots:(NSArray<DOLVisualHotspotSpec*>*)hotspots {
  _hotspots = [hotspots copy];
  _lastHighlighted = [NSSet set];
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
  if (self.style == DOLVisualControllerStyleXboxSeriesX) {
    // Authentic matte carbon-black Xbox Series X controller silhouette.
    // Top glossy shoulder/bumper bridge shelf behind the main body.
    UIBezierPath* bridge = [UIBezierPath bezierPathWithRoundedRect:rc(0.16, 0.12, 0.68, 0.14)
                                                      cornerRadius:b.size.height * 0.08];
    [[UIColor colorWithRed:0.08 green:0.09 blue:0.11 alpha:0.96] setFill];
    [bridge fill];

    // Sculpted Xbox Series X ergonomic body & twin tapered grips.
    UIBezierPath* shell = [UIBezierPath bezierPath];
    [shell moveToPoint:pt(0.22, 0.17)];
    [shell addQuadCurveToPoint:pt(0.50, 0.15) controlPoint:pt(0.36, 0.14)];
    [shell addQuadCurveToPoint:pt(0.78, 0.17) controlPoint:pt(0.64, 0.14)];
    [shell addCurveToPoint:pt(0.95, 0.48) controlPoint1:pt(0.89, 0.20) controlPoint2:pt(0.95, 0.32)];
    [shell addCurveToPoint:pt(0.90, 0.92) controlPoint1:pt(0.96, 0.70) controlPoint2:pt(0.95, 0.87)];
    [shell addCurveToPoint:pt(0.73, 0.91) controlPoint1:pt(0.84, 0.97) controlPoint2:pt(0.76, 0.96)];
    [shell addCurveToPoint:pt(0.65, 0.76) controlPoint1:pt(0.70, 0.85) controlPoint2:pt(0.68, 0.79)];
    [shell addQuadCurveToPoint:pt(0.50, 0.74) controlPoint:pt(0.58, 0.74)];
    [shell addQuadCurveToPoint:pt(0.35, 0.76) controlPoint:pt(0.42, 0.74)];
    [shell addCurveToPoint:pt(0.27, 0.91) controlPoint1:pt(0.32, 0.79) controlPoint2:pt(0.30, 0.85)];
    [shell addCurveToPoint:pt(0.10, 0.92) controlPoint1:pt(0.24, 0.96) controlPoint2:pt(0.16, 0.97)];
    [shell addCurveToPoint:pt(0.05, 0.48) controlPoint1:pt(0.05, 0.87) controlPoint2:pt(0.04, 0.70)];
    [shell addCurveToPoint:pt(0.22, 0.17) controlPoint1:pt(0.05, 0.32) controlPoint2:pt(0.11, 0.20)];
    [shell closePath];

    [[UIColor colorWithRed:0.12 green:0.13 blue:0.16 alpha:0.98] setFill];
    [shell fill];
    [[UIColor colorWithRed:0.34 green:0.38 blue:0.46 alpha:0.75] setStroke];
    shell.lineWidth = 2.0;
    [shell stroke];

    // Subtle textured grip contour lines on left & right handles.
    [[UIColor colorWithWhite:0.55 alpha:0.16] setStroke];
    UIBezierPath* leftGrip = [UIBezierPath bezierPath];
    [leftGrip moveToPoint:pt(0.11, 0.55)];
    [leftGrip addQuadCurveToPoint:pt(0.16, 0.89) controlPoint:pt(0.09, 0.74)];
    leftGrip.lineWidth = 1.5;
    [leftGrip stroke];
    UIBezierPath* rightGrip = [UIBezierPath bezierPath];
    [rightGrip moveToPoint:pt(0.89, 0.55)];
    [rightGrip addQuadCurveToPoint:pt(0.84, 0.89) controlPoint:pt(0.91, 0.74)];
    rightGrip.lineWidth = 1.5;
    [rightGrip stroke];

    // Asymmetric recessed wells: Left Stick (upper-left), faceted hybrid D-Pad (lower-left),
    // Right Stick (lower-right), and ABXY face island (upper-right).
    [[UIColor colorWithRed:0.07 green:0.08 blue:0.10 alpha:0.94] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:rc(0.14, 0.26, 0.17, 0.27)] fill];
    [[UIBezierPath bezierPathWithOvalInRect:rc(0.57, 0.53, 0.17, 0.27)] fill];
    // Iconic octagonal faceted Xbox Series X D-Pad dish.
    CGRect dp = rc(0.27, 0.54, 0.16, 0.25);
    CGFloat mx = CGRectGetMidX(dp), my = CGRectGetMidY(dp);
    CGFloat rx = dp.size.width * 0.5, ry = dp.size.height * 0.5;
    UIBezierPath* oct = [UIBezierPath bezierPath];
    for (int k = 0; k < 8; ++k) {
      CGFloat ang = (CGFloat)(M_PI / 8.0 + k * (M_PI / 4.0));
      CGPoint p = CGPointMake(mx + cos(ang) * rx, my + sin(ang) * ry);
      if (k == 0) [oct moveToPoint:p];
      else [oct addLineToPoint:p];
    }
    [oct closePath];
    [oct fill];
    [[UIColor colorWithWhite:0.45 alpha:0.35] setStroke];
    oct.lineWidth = 1.2;
    [oct stroke];

    // Right ABXY subtle dark glossy cluster well.
    [[UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.88] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:rc(0.65, 0.22, 0.26, 0.39)] fill];

    // Subtle Xbox green halo around the center Xbox Guide button.
    [[UIColor colorWithRed:0.09 green:0.65 blue:0.25 alpha:0.32] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:rc(0.452, 0.172, 0.096, 0.146)] fill];
  } else if (self.style == DOLVisualControllerStyleGameCube) {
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
      UIColor* ledColor = (led == self.playerSlot)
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
  UIButton* _viewModeButton;
  UIButton* _extButton;
  UIButton* _profileButton;
  UIButton* _playerButton;
  UILabel* _statusLabel;
  UILabel* _hintLabel;
  DOLControllerCanvasView* _canvasView;
  BOOL _xboxVisualMode;
  BOOL _loading;
  NSTimer* _listenTimer;
  NSTimer* _liveHighlightTimer;
  __weak UIAlertController* _listenAlert;
  NSMutableSet<NSString*>* _baselinePressed;
  BOOL _inputCaptureSuspended;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _xboxVisualMode = YES;
  }
  return self;
}

- (NSString*)locale {
  return self.labels[@"__locale"] ?: @"en";
}

- (NSString*)vtext:(NSString*)key {
  return DOLVisualMapperText(key, [self locale]);
}

- (BOOL)isMarioKartWiiSession {
  const std::string idStr =
      ([self.gameId isKindOfClass:NSString.class] && self.gameId.UTF8String)
          ? std::string(self.gameId.UTF8String) : std::string();
  const std::string titleStr =
      ([self.gameTitle isKindOfClass:NSString.class] && self.gameTitle.UTF8String)
          ? std::string(self.gameTitle.UTF8String) : std::string();
  return DolphinControllerProfiles::IsMarioKartWiiGame(idStr, titleStr);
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

- (DOLVisualControllerStyle)consoleStyle {
  if (!self.wii) return DOLVisualControllerStyleGameCube;
  NSString* ext = [self activeExtensionName].lowercaseString;
  if ([ext containsString:@"classic"]) return DOLVisualControllerStyleWiiClassic;
  return DOLVisualControllerStyleWiiNunchuk;
}

- (DOLVisualControllerStyle)currentStyle {
  return _xboxVisualMode ? DOLVisualControllerStyleXboxSeriesX : [self consoleStyle];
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

  _viewModeButton = makePill(@"dolphinVisualMapperViewModeButton", @selector(viewModePillPressed));
  _extButton = makePill(@"dolphinVisualMapperExtensionButton", @selector(extensionPillPressed));
  _profileButton = makePill(@"dolphinVisualMapperProfileButton", @selector(profilePillPressed));
  _playerButton = makePill(@"dolphinVisualMapperPlayerButton", @selector(playerPillPressed));
  [topBar addArrangedSubview:_viewModeButton];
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
  _statusLabel.userInteractionEnabled = YES;
  [_statusLabel addGestureRecognizer:[[UITapGestureRecognizer alloc]
      initWithTarget:self action:@selector(statusLabelTapped)]];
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
  _hintLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
  _hintLabel.textColor = UIColor.secondaryLabelColor;
  _hintLabel.textAlignment = NSTextAlignmentCenter;
  _hintLabel.numberOfLines = 2;
  _hintLabel.lineBreakMode = NSLineBreakByWordWrapping;
  _hintLabel.text = [self vtext:@"xboxTapHint"];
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
  [self startLiveHighlightTimer];
}

- (void)viewWillDisappear:(BOOL)animated {
  [super viewWillDisappear:animated];
  [self stopListeningForInput];
  [self stopLiveHighlightTimer];
}

- (void)dealloc {
  [self stopListeningForInput];
  [self stopLiveHighlightTimer];
  [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)startLiveHighlightTimer {
  [self stopLiveHighlightTimer];
  __weak DOLVisualControllerMapperController* weakSelf = self;
  _liveHighlightTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 20.0) repeats:YES block:^(__unused NSTimer* t) {
    DOLVisualControllerMapperController* strong = weakSelf;
    if (!strong) { [t invalidate]; return; }
    if (!strong->_xboxVisualMode || strong->_listenAlert) {
      [strong->_canvasView updateHighlightedInputs:[NSSet set]];
      return;
    }
    [strong->_canvasView updateHighlightedInputs:[strong currentPressedPhysicalInputs]];
  }];
}

- (void)stopLiveHighlightTimer {
  [_liveHighlightTimer invalidate];
  _liveHighlightTimer = nil;
}

- (void)viewModePillPressed {
  _xboxVisualMode = !_xboxVisualMode;
  [self rebuildCanvas];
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

- (NSArray<NSDictionary*>*)availableSingleActionsForCurrentConsole {
  const DOLVisualControllerStyle console = [self consoleStyle];
  const BOOL mkw = [self isMarioKartWiiSession];
  NSMutableArray<NSDictionary*>* actions = [NSMutableArray array];
  auto add = ^(NSString* cid, NSString* shortLabel, NSString* fullLabel, NSString* analogPairId) {
    [actions addObject:@{
      @"id": cid,
      @"short": shortLabel,
      @"title": fullLabel,
      @"analogPair": analogPairId ?: @"",
    }];
  };
  if (console == DOLVisualControllerStyleGameCube) {
    add(@"Triggers/R", mkw ? [NSString stringWithFormat:@"R · %@", [self vtext:@"shortDrift"]] : @"GC R",
        mkw ? [NSString stringWithFormat:@"GC R — %@", [self vtext:@"actDrift"]] : @"GameCube R",
        @"Triggers/R-Analog");
    add(@"Buttons/A", mkw ? [NSString stringWithFormat:@"A · %@", [self vtext:@"shortAccel"]] : @"GC A",
        mkw ? [NSString stringWithFormat:@"GC A — %@", [self vtext:@"actAccel"]] : @"GameCube A", nil);
    add(@"Triggers/L", mkw ? [NSString stringWithFormat:@"L · %@", [self vtext:@"shortItem"]] : @"GC L",
        mkw ? [NSString stringWithFormat:@"GC L — %@", [self vtext:@"actItem"]] : @"GameCube L",
        @"Triggers/L-Analog");
    add(@"Buttons/B", mkw ? [NSString stringWithFormat:@"B · %@", [self vtext:@"shortBrake"]] : @"GC B",
        mkw ? [NSString stringWithFormat:@"GC B — %@", [self vtext:@"actBrake"]] : @"GameCube B", nil);
    add(@"Buttons/Z", mkw ? [NSString stringWithFormat:@"Z · %@", [self vtext:@"shortRear"]] : @"GC Z",
        mkw ? [NSString stringWithFormat:@"GC Z — %@", [self vtext:@"actRearView"]] : @"GameCube Z", nil);
    add(@"D-Pad/Up", mkw ? [NSString stringWithFormat:@"↑ · %@", [self vtext:@"shortTrick"]] : @"D-Pad ↑",
        mkw ? [NSString stringWithFormat:@"GC D-Pad ↑ — %@", [self vtext:@"actTrickUp"]] : @"GameCube D-Pad ↑", nil);
    add(@"Buttons/X", @"GC X", @"GameCube X", nil);
    add(@"Buttons/Y", @"GC Y", @"GameCube Y", nil);
    add(@"Buttons/Start", mkw ? [self vtext:@"actPause"] : @"Start",
        mkw ? [NSString stringWithFormat:@"GC Start — %@", [self vtext:@"actPause"]] : @"GameCube Start", nil);
  } else if (console == DOLVisualControllerStyleWiiClassic) {
    add(@"Extension/Classic/Triggers/R", mkw ? [NSString stringWithFormat:@"R · %@", [self vtext:@"shortDrift"]] : @"Class. R",
        mkw ? [NSString stringWithFormat:@"Classic R — %@", [self vtext:@"actDrift"]] : @"Wii Classic R",
        @"Extension/Classic/Triggers/R-Analog");
    add(@"Extension/Classic/Buttons/A", mkw ? [NSString stringWithFormat:@"A · %@", [self vtext:@"shortAccel"]] : @"Class. A",
        mkw ? [NSString stringWithFormat:@"Classic A — %@", [self vtext:@"actAccel"]] : @"Wii Classic A", nil);
    add(@"Extension/Classic/Triggers/L", mkw ? [NSString stringWithFormat:@"L · %@", [self vtext:@"shortItem"]] : @"Class. L",
        mkw ? [NSString stringWithFormat:@"Classic L — %@", [self vtext:@"actItem"]] : @"Wii Classic L",
        @"Extension/Classic/Triggers/L-Analog");
    add(@"Extension/Classic/Buttons/B", mkw ? [NSString stringWithFormat:@"B · %@", [self vtext:@"shortBrake"]] : @"Class. B",
        mkw ? [NSString stringWithFormat:@"Classic B — %@", [self vtext:@"actBrake"]] : @"Wii Classic B", nil);
    add(@"Extension/Classic/Buttons/ZL", mkw ? [NSString stringWithFormat:@"ZL · %@", [self vtext:@"shortRear"]] : @"ZL",
        mkw ? [NSString stringWithFormat:@"Classic ZL — %@", [self vtext:@"actRearView"]] : @"Wii Classic ZL", nil);
    add(@"Extension/Classic/Buttons/ZR", @"ZR", @"Wii Classic ZR", nil);
    add(@"Extension/Classic/D-Pad/Up", mkw ? [NSString stringWithFormat:@"↑ · %@", [self vtext:@"shortTrick"]] : @"D-Pad ↑",
        mkw ? [NSString stringWithFormat:@"Classic D-Pad ↑ — %@", [self vtext:@"actTrickUp"]] : @"Wii Classic D-Pad ↑", nil);
    add(@"Extension/Classic/Buttons/X", @"Class. X", @"Wii Classic X", nil);
    add(@"Extension/Classic/Buttons/Y", @"Class. Y", @"Wii Classic Y", nil);
    add(@"Extension/Classic/Buttons/+", mkw ? [self vtext:@"actPause"] : @"Classic +",
        mkw ? [NSString stringWithFormat:@"Classic + — %@", [self vtext:@"actPause"]] : @"Wii Classic +", nil);
    add(@"Extension/Classic/Buttons/-", @"Classic -", @"Wii Classic -", nil);
    add(@"Extension/Classic/Buttons/Home", @"Home", @"Wii Classic Home", nil);
  } else {
    // Wii Remote + Nunchuk
    add(@"Buttons/B", mkw ? [NSString stringWithFormat:@"B · %@", [self vtext:@"shortDrift"]] : @"Wii B",
        mkw ? [NSString stringWithFormat:@"Wii B — %@", [self vtext:@"actDriftBrake"]] : @"Wii B", nil);
    add(@"Buttons/A", mkw ? [NSString stringWithFormat:@"A · %@", [self vtext:@"shortAccel"]] : @"Wii A",
        mkw ? [NSString stringWithFormat:@"Wii A — %@", [self vtext:@"actAccel"]] : @"Wii A", nil);
    add(@"Extension/Nunchuk/Buttons/Z", mkw ? [NSString stringWithFormat:@"Z · %@", [self vtext:@"shortItem"]] : @"Nunchuk Z",
        mkw ? [NSString stringWithFormat:@"Nunchuk Z — %@", [self vtext:@"actItem"]] : @"Nunchuk Z", nil);
    add(@"Extension/Nunchuk/Buttons/C", mkw ? [NSString stringWithFormat:@"C · %@", [self vtext:@"shortRear"]] : @"Nunchuk C",
        mkw ? [NSString stringWithFormat:@"Nunchuk C — %@", [self vtext:@"actRearView"]] : @"Nunchuk C", nil);
    if (self.shakeSession) {
      add(DOLShakeAssignmentControlId(), mkw ? [self vtext:@"shortTrick"] : [self vtext:@"shake"],
          mkw ? [NSString stringWithFormat:@"Wii — %@", [self vtext:@"actTrickShake"]] : [self vtext:@"shake"], nil);
    }
    add(@"Buttons/+", mkw ? [self vtext:@"actPause"] : @"Wii +",
        mkw ? [NSString stringWithFormat:@"Wii + — %@", [self vtext:@"actPause"]] : @"Wii +", nil);
    add(@"Buttons/-", @"Wii -", @"Wii -", nil);
    add(@"Buttons/1", @"Wii 1", @"Wii 1", nil);
    add(@"Buttons/2", @"Wii 2", @"Wii 2", nil);
    add(@"Buttons/Home", @"Home", @"Wii Home", nil);
  }
  return actions;
}

- (NSArray<NSDictionary*>*)availableClusterActionsForCurrentConsole {
  const DOLVisualControllerStyle console = [self consoleStyle];
  const BOOL mkw = [self isMarioKartWiiSession];
  if (console == DOLVisualControllerStyleGameCube) {
    return @[
      @{ @"short": mkw ? [self vtext:@"actSteer"] : [self vtext:@"mainStick"],
         @"title": mkw ? [NSString stringWithFormat:@"%@ — %@", [self vtext:@"mainStick"], [self vtext:@"actSteer"]] : [self vtext:@"mainStick"],
         @"ids": @[@"Main Stick/Up", @"Main Stick/Down", @"Main Stick/Left", @"Main Stick/Right"] },
      @{ @"short": [self vtext:@"cStick"], @"title": [self vtext:@"cStick"],
         @"ids": @[@"C-Stick/Up", @"C-Stick/Down", @"C-Stick/Left", @"C-Stick/Right"] },
      @{ @"short": [self vtext:@"dpad"], @"title": [self vtext:@"dpad"],
         @"ids": @[@"D-Pad/Up", @"D-Pad/Down", @"D-Pad/Left", @"D-Pad/Right"] },
    ];
  } else if (console == DOLVisualControllerStyleWiiClassic) {
    return @[
      @{ @"short": mkw ? [self vtext:@"actSteer"] : [self vtext:@"leftStick"],
         @"title": mkw ? [NSString stringWithFormat:@"%@ — %@", [self vtext:@"leftStick"], [self vtext:@"actSteer"]] : [self vtext:@"leftStick"],
         @"ids": @[@"Extension/Classic/Left Stick/Up", @"Extension/Classic/Left Stick/Down",
                   @"Extension/Classic/Left Stick/Left", @"Extension/Classic/Left Stick/Right"] },
      @{ @"short": [self vtext:@"rightStick"], @"title": [self vtext:@"rightStick"],
         @"ids": @[@"Extension/Classic/Right Stick/Up", @"Extension/Classic/Right Stick/Down",
                   @"Extension/Classic/Right Stick/Left", @"Extension/Classic/Right Stick/Right"] },
      @{ @"short": [self vtext:@"dpad"], @"title": [self vtext:@"dpad"],
         @"ids": @[@"Extension/Classic/D-Pad/Up", @"Extension/Classic/D-Pad/Down",
                   @"Extension/Classic/D-Pad/Left", @"Extension/Classic/D-Pad/Right"] },
    ];
  }
  return @[
    @{ @"short": mkw ? [self vtext:@"actSteer"] : @"Nunchuk",
       @"title": mkw ? [NSString stringWithFormat:@"Nunchuk %@ — %@", [self vtext:@"stick"], [self vtext:@"actSteer"]]
                     : [NSString stringWithFormat:@"Nunchuk %@", [self vtext:@"stick"]],
       @"ids": @[@"Extension/Nunchuk/Stick/Up", @"Extension/Nunchuk/Stick/Down",
                 @"Extension/Nunchuk/Stick/Left", @"Extension/Nunchuk/Stick/Right"] },
    @{ @"short": [self vtext:@"dpad"], @"title": [NSString stringWithFormat:@"Wii %@", [self vtext:@"dpad"]],
       @"ids": @[@"D-Pad/Up", @"D-Pad/Down", @"D-Pad/Left", @"D-Pad/Right"] },
    @{ @"short": [self vtext:@"actPointer"], @"title": [self vtext:@"actPointer"],
       @"ids": @[@"IR/Up", @"IR/Down", @"IR/Left", @"IR/Right"] },
  ];
}

- (NSString*)xboxDevicePrefixForExpressions {
  // Never fall back to another player's controller (MFi/0/...) when this player
  // has no MFi controller assigned: returning "" keeps expressions unqualified
  // so bindings follow this player's own DefaultDevice once assigned.
  return @"";
}

// Match strictly the physical GCController assigned to the selected player slot.
// Supports up to 4 strictly identical controllers via exact per-process controllerToken,
// with safe fallback to playerIndex + same-vendor ordinal. Returns nil if this player
// has no MFi controller assigned (never listens to Player 1's controller by mistake).
- (GCController* _Nullable)assignedGCControllerForSelectedSlot {
  NSString* slotDevice =
      [self.snapshot[@"device"] isKindOfClass:NSString.class] ? self.snapshot[@"device"] : @"";
  if (![slotDevice hasPrefix:@"MFi/"]) return nil;

  NSMutableArray<GCController*>* liveGamepads = [NSMutableArray array];
  for (GCController* gc in [GCController controllers]) {
    if (gc.extendedGamepad || gc.microGamepad) [liveGamepads addObject:gc];
  }
  if (!liveGamepads.count) return nil;

  NSDictionary* matchedEntry = nil;
  id devices = self.snapshot[@"devices"];
  if ([devices isKindOfClass:NSArray.class]) {
    for (id item in (NSArray*)devices) {
      if ([item isKindOfClass:NSDictionary.class] && [item[@"name"] isEqual:slotDevice]) {
        matchedEntry = (NSDictionary*)item;
        break;
      }
    }
  }

  // Pass 1: Exact pointer identity token reported by NeoStationBridge.
  if ([matchedEntry[@"controllerToken"] isKindOfClass:NSNumber.class]) {
    const uint64_t token = [matchedEntry[@"controllerToken"] unsignedLongLongValue];
    if (token != 0) {
      for (GCController* gc in liveGamepads) {
        if ((uint64_t)(uintptr_t)(__bridge void*)gc == token) return gc;
      }
    }
  }

  // Pass 2: Match by GCController.playerIndex + vendorName (handles mock/older snapshots).
  NSArray<NSString*>* parts = [slotDevice componentsSeparatedByString:@"/"];
  NSInteger wantedOrdinal = parts.count >= 2 ? [parts[1] integerValue] : 0;
  NSString* wantedVendor = parts.count >= 3
      ? [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)] componentsJoinedByString:@"/"]
      : @"";
  if ([matchedEntry[@"playerIndex"] isKindOfClass:NSNumber.class]) {
    const NSInteger expectedIdx = [matchedEntry[@"playerIndex"] integerValue];
    if (expectedIdx >= 0 && expectedIdx <= 3) {
      for (GCController* gc in liveGamepads) {
        NSString* v = gc.vendorName.length ? gc.vendorName : @"Unknown Controller";
        if (gc.playerIndex == (GCControllerPlayerIndex)expectedIdx &&
            (!wantedVendor.length || [v isEqualToString:wantedVendor])) {
          return gc;
        }
      }
    }
  }

  // Pass 3: Match strictly by same-vendor ordinal (MFi/<ordinal>/<vendorName>).
  NSInteger seen = 0;
  for (GCController* gc in liveGamepads) {
    NSString* v = gc.vendorName.length ? gc.vendorName : @"Unknown Controller";
    if (!wantedVendor.length || [v isEqualToString:wantedVendor]) {
      if (seen == wantedOrdinal) return gc;
      ++seen;
    }
  }
  return nil;
}

- (void)statusLabelTapped {
  [self presentDevicePickerFromSourceView:_statusLabel];
}

- (void)presentDevicePickerFromSourceView:(UIView*)sourceView {
  NSString* currentDevice =
      [self.snapshot[@"device"] isKindOfClass:NSString.class] ? self.snapshot[@"device"] : @"";
  NSArray* devices = [self.snapshot[@"devices"] isKindOfClass:NSArray.class] ? self.snapshot[@"devices"] : @[];
  NSArray* slotDevices =
      [self.snapshot[@"slotDevices"] isKindOfClass:NSArray.class] ? self.snapshot[@"slotDevices"] : @[];
  UIAlertController* sheet = [UIAlertController
      alertControllerWithTitle:[NSString stringWithFormat:@"%@ · %@%ld",
                                [self vtext:@"chooseController"], [self vtext:@"playerPrefix"], (long)self.slot + 1]
      message:nil preferredStyle:UIAlertControllerStyleActionSheet];
  __weak DOLVisualControllerMapperController* weakSelf = self;

  if (self.slot > 0) {
    const BOOL isOff = !currentDevice.length ||
        ([self.snapshot[@"portActive"] isKindOfClass:NSNumber.class] && ![self.snapshot[@"portActive"] boolValue]);
    NSString* noneTitle = isOff
        ? [@"✓ " stringByAppendingString:[self vtext:@"portNoneChoice"]]
        : [self vtext:@"portNoneChoice"];
    [sheet addAction:[UIAlertAction actionWithTitle:noneTitle style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
      [weakSelf applyAndRefresh:@{@"kind": @"device", @"device": @"",
                                  @"wii": @(weakSelf.wii), @"slot": @(weakSelf.slot)}];
    }]];
  }

  for (id item in devices) {
    if (![item isKindOfClass:NSDictionary.class]) continue;
    NSString* name = item[@"name"];
    if (![name isKindOfClass:NSString.class]) continue;
    const BOOL isTouch = [name isEqual:self.wii ? @"iOS/4/Touchscreen" : @"iOS/0/Touchscreen"];
    if (![name hasPrefix:@"MFi/"] && !(self.slot == 0 && isTouch)) continue;
    NSString* friendly = DOLFriendlyDeviceName(name, devices, [self locale]);
    NSInteger ownerSlot = -1;
    for (NSUInteger s = 0; s < slotDevices.count && s < 4; ++s) {
      if ((NSInteger)s != self.slot && [slotDevices[s] isEqual:name]) {
        ownerSlot = (NSInteger)s;
        break;
      }
    }
    if (ownerSlot >= 0) {
      friendly = [NSString stringWithFormat:@"%@ (%@%ld)", friendly, [self vtext:@"playerPrefix"], (long)ownerSlot + 1];
    }
    const BOOL selected = [name isEqual:currentDevice];
    NSString* title = selected ? [@"✓ " stringByAppendingString:friendly] : friendly;
    [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
      [weakSelf applyAndRefresh:@{@"kind": @"device", @"device": name,
                                  @"wii": @(weakSelf.wii), @"slot": @(weakSelf.slot)}];
    }]];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:[self vtext:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = sourceView ?: self.view;
  sheet.popoverPresentationController.sourceRect = sourceView ? sourceView.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
  [self presentViewController:sheet animated:YES completion:nil];
}

- (BOOL)isDigitalControlId:(NSString*)controlId {
  return [controlId isEqual:@"Triggers/L"] || [controlId isEqual:@"Triggers/R"] ||
         [controlId isEqual:@"Extension/Classic/Triggers/L"] || [controlId isEqual:@"Extension/Classic/Triggers/R"] ||
         [controlId hasPrefix:@"Buttons/"] || [controlId hasPrefix:@"Extension/Nunchuk/Buttons/"] ||
         [controlId hasPrefix:@"Extension/Classic/Buttons/"] || [controlId hasPrefix:@"D-Pad/"] ||
         [controlId hasPrefix:@"Extension/Classic/D-Pad/"] || [controlId isEqual:DOLShakeAssignmentControlId()];
}

- (NSString*)xboxActionBadgeForInputName:(NSString*)inputName {
  if (!inputName.UTF8String) return @"—";
  const std::string target(inputName.UTF8String);
  NSMutableArray<NSString*>* matched = [NSMutableArray array];
  for (NSDictionary* act in [self availableSingleActionsForCurrentConsole]) {
    NSString* expr = [self expressionForControlId:act[@"id"]];
    if (expr.UTF8String && DolphinControllerProfiles::ExpressionContainsInput(expr.UTF8String, target)) {
      NSString* s = act[@"short"];
      if (s.length && ![matched containsObject:s]) [matched addObject:s];
    }
  }
  if (!matched.count) return @"—";
  if (matched.count == 1) return matched[0];
  return [NSString stringWithFormat:@"%@/%@", matched[0], matched[1]];
}

- (NSString*)xboxClusterBadgeForInputs:(NSArray<NSString*>*)inputs {
  if (inputs.count != 4 || !inputs[0].UTF8String) return @"—";
  const std::string upTarget(inputs[0].UTF8String);
  for (NSDictionary* cl in [self availableClusterActionsForCurrentConsole]) {
    NSArray<NSString*>* ids = cl[@"ids"];
    if (ids.count == 4) {
      NSString* upExpr = [self expressionForControlId:ids[0]];
      if (upExpr.UTF8String && DolphinControllerProfiles::ExpressionContainsInput(upExpr.UTF8String, upTarget)) {
        return cl[@"short"];
      }
    }
  }
  return @"—";
}

- (void)rebuildCanvas {
  const DOLVisualControllerStyle style = [self currentStyle];
  const DOLVisualControllerStyle console = [self consoleStyle];
  self.title = style == DOLVisualControllerStyleXboxSeriesX ? [self vtext:@"navXbox"]
      : (style == DOLVisualControllerStyleGameCube ? [self vtext:@"navGC"]
      : (style == DOLVisualControllerStyleWiiClassic ? [self vtext:@"navClassic"] : [self vtext:@"navWii"]));
  _typeControl.selectedSegmentIndex = self.wii ? 1 : 0;
  [_viewModeButton setTitle:(_xboxVisualMode ? [self vtext:@"viewConsole"] : [self vtext:@"viewXbox"])
                   forState:UIControlStateNormal];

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

  NSString* consoleTag = console == DOLVisualControllerStyleGameCube ? @"GameCube"
      : [NSString stringWithFormat:@"Wii (%@)", [self activeExtensionName]];
  NSString* dev = [self.snapshot[@"device"] isKindOfClass:NSString.class] ? self.snapshot[@"device"] : @"";
  NSArray* devices = [self.snapshot[@"devices"] isKindOfClass:NSArray.class] ? self.snapshot[@"devices"] : @[];
  if ([dev hasPrefix:@"MFi/"]) {
    NSString* shortDev = DOLFriendlyDeviceName(dev, devices, [self locale]);
    _statusLabel.text = [NSString stringWithFormat:@"● %@ : %@ · %@%ld · %@",
        [self vtext:@"connected"], shortDev, [self vtext:@"playerPrefix"], (long)self.slot + 1, consoleTag];
    _statusLabel.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:0.55 alpha:1.0];
  } else if (self.slot > 0) {
    _statusLabel.text = [NSString stringWithFormat:@"○ %@ · %@%ld · %@",
        [self vtext:@"portOff"], [self vtext:@"playerPrefix"], (long)self.slot + 1, consoleTag];
    _statusLabel.textColor = UIColor.secondaryLabelColor;
  } else {
    _statusLabel.text = [NSString stringWithFormat:@"○ %@ · %@", [self vtext:@"touchOnly"], consoleTag];
    _statusLabel.textColor = UIColor.secondaryLabelColor;
  }

  if ([self isMarioKartWiiSession]) {
    _hintLabel.text = [self vtext:@"mkwDriftTip"];
    _hintLabel.textColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.42 alpha:0.95];
  } else {
    _hintLabel.text = _xboxVisualMode ? [self vtext:@"xboxTapHint"] : [self vtext:@"tapHint"];
    _hintLabel.textColor = UIColor.secondaryLabelColor;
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

  auto makeXboxSpot = ^(NSString* title, NSString* inputName, CGRect nr, UIColor* fill, UIColor* accent, BOOL circle) {
    DOLVisualHotspotSpec* s = [DOLVisualHotspotSpec new];
    s.title = title;
    s.controlIds = @[];
    s.physicalInputName = inputName;
    s.identifier = [NSString stringWithFormat:@"dolphinVisualXbox.%@", title];
    s.badge = [self xboxActionBadgeForInputName:inputName];
    s.normalizedRect = nr;
    s.fillColor = fill;
    s.accentColor = accent;
    s.circular = circle;
    return s;
  };

  auto makeXboxCluster = ^(NSString* title, NSArray<NSString*>* inputs, CGRect nr, UIColor* fill, UIColor* accent, BOOL circle) {
    DOLVisualHotspotSpec* s = [DOLVisualHotspotSpec new];
    s.title = title;
    s.controlIds = @[];
    s.physicalClusterInputs = inputs;
    s.identifier = [NSString stringWithFormat:@"dolphinVisualXbox.%@", title];
    s.badge = [self xboxClusterBadgeForInputs:inputs];
    s.normalizedRect = nr;
    s.fillColor = fill;
    s.accentColor = accent;
    s.circular = circle;
    return s;
  };

  UIColor* darkGray = [UIColor colorWithRed:0.17 green:0.18 blue:0.23 alpha:1.0];
  UIColor* xboxCharcoal = [UIColor colorWithRed:0.15 green:0.16 blue:0.20 alpha:1.0];
  UIColor* xboxTrigger = [UIColor colorWithRed:0.20 green:0.22 blue:0.28 alpha:1.0];
  UIColor* lightSlate = [UIColor colorWithRed:0.28 green:0.30 blue:0.37 alpha:1.0];
  UIColor* gcGreen = [UIColor colorWithRed:0.10 green:0.56 blue:0.34 alpha:1.0];
  UIColor* xboxGreen = [UIColor colorWithRed:0.08 green:0.54 blue:0.22 alpha:1.0];
  UIColor* gcRed = [UIColor colorWithRed:0.74 green:0.16 blue:0.20 alpha:1.0];
  UIColor* xboxBlue = [UIColor colorWithRed:0.12 green:0.40 blue:0.86 alpha:1.0];
  UIColor* gcYellow = [UIColor colorWithRed:0.68 green:0.52 blue:0.06 alpha:1.0];
  UIColor* gcBlueZ = [UIColor colorWithRed:0.22 green:0.30 blue:0.74 alpha:1.0];
  UIColor* wiiBlue = [UIColor colorWithRed:0.12 green:0.46 blue:0.86 alpha:1.0];
  UIColor* indigo = UIColor.systemIndigoColor;

  NSMutableArray<DOLVisualHotspotSpec*>* spots = [NSMutableArray array];
  if (style == DOLVisualControllerStyleXboxSeriesX) {
    // Top trigger & bumper row (LT / LB on left, RB / RT on right).
    [spots addObject:makeXboxSpot(@"LT", @"L Trigger", CGRectMake(0.05, 0.01, 0.16, 0.14), xboxTrigger, UIColor.systemCyanColor, NO)];
    [spots addObject:makeXboxSpot(@"LB", @"L Shoulder", CGRectMake(0.23, 0.02, 0.16, 0.13), xboxCharcoal, UIColor.systemGray2Color, NO)];
    [spots addObject:makeXboxSpot(@"RB", @"R Shoulder", CGRectMake(0.61, 0.02, 0.16, 0.13), xboxCharcoal, UIColor.systemCyanColor, NO)];
    [spots addObject:makeXboxSpot(@"RT", @"R Trigger", CGRectMake(0.79, 0.01, 0.16, 0.14), xboxTrigger, UIColor.systemCyanColor, NO)];

    // Center Xbox Guide, View (Select) & Menu buttons.
    [spots addObject:makeXboxSpot(@"Xbox", @"Home", CGRectMake(0.45, 0.18, 0.10, 0.14), xboxGreen, UIColor.systemGreenColor, YES)];
    [spots addObject:makeXboxSpot(@"Select", @"Options", CGRectMake(0.35, 0.34, 0.11, 0.15), xboxCharcoal, UIColor.systemTealColor, YES)];
    [spots addObject:makeXboxSpot(@"Menu", @"Menu", CGRectMake(0.54, 0.34, 0.11, 0.15), xboxCharcoal, UIColor.systemGray2Color, YES)];

    // Left asymmetric thumbstick, L3 click & hybrid D-Pad.
    [spots addObject:makeXboxCluster(@"L-Stick", @[@"L Stick Y+", @"L Stick Y-", @"L Stick X-", @"L Stick X+"],
        CGRectMake(0.14, 0.27, 0.17, 0.26), darkGray, UIColor.whiteColor, YES)];
    [spots addObject:makeXboxSpot(@"L3", @"L Stick", CGRectMake(0.03, 0.45, 0.10, 0.13), xboxCharcoal, UIColor.systemGrayColor, NO)];
    [spots addObject:makeXboxCluster(@"D-Pad", @[@"D-Pad Up", @"D-Pad Down", @"D-Pad Left", @"D-Pad Right"],
        CGRectMake(0.27, 0.55, 0.16, 0.24), darkGray, UIColor.systemGray2Color, NO)];

    // Iconic colored Xbox Series X face buttons (Y / X / B / A).
    [spots addObject:makeXboxSpot(@"Y", @"Button Y", CGRectMake(0.73, 0.21, 0.10, 0.15), gcYellow, UIColor.systemYellowColor, YES)];
    [spots addObject:makeXboxSpot(@"X", @"Button X", CGRectMake(0.64, 0.33, 0.10, 0.15), xboxBlue, UIColor.systemBlueColor, YES)];
    [spots addObject:makeXboxSpot(@"B", @"Button B", CGRectMake(0.82, 0.33, 0.10, 0.15), gcRed, UIColor.systemRedColor, YES)];
    [spots addObject:makeXboxSpot(@"A", @"Button A", CGRectMake(0.73, 0.45, 0.10, 0.15), xboxGreen, UIColor.systemGreenColor, YES)];

    // Right thumbstick & R3 click.
    [spots addObject:makeXboxCluster(@"R-Stick", @[@"R Stick Y+", @"R Stick Y-", @"R Stick X-", @"R Stick X+"],
        CGRectMake(0.57, 0.54, 0.17, 0.26), darkGray, UIColor.whiteColor, YES)];
    [spots addObject:makeXboxSpot(@"R3", @"R Stick", CGRectMake(0.76, 0.68, 0.10, 0.13), xboxCharcoal, UIColor.systemGrayColor, NO)];
  } else if (style == DOLVisualControllerStyleGameCube) {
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
  _canvasView.playerSlot = self.slot;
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
  const BOOL hasPhysical = self.slot == 0
      ? DOLHasPhysicalControllerInSnapshot(self.snapshot)
      : DOLSlotHasPhysicalControllerInSnapshot(self.snapshot);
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
  NSArray* slotDevices =
      [self.snapshot[@"slotDevices"] isKindOfClass:NSArray.class] ? self.snapshot[@"slotDevices"] : @[];
  NSArray* devices = [self.snapshot[@"devices"] isKindOfClass:NSArray.class] ? self.snapshot[@"devices"] : @[];
  __weak DOLVisualControllerMapperController* weakSelf = self;
  for (NSInteger p = 0; p < 4; ++p) {
    NSString* dev = (p < (NSInteger)slotDevices.count && [slotDevices[p] isKindOfClass:NSString.class])
        ? slotDevices[p] : @"";
    NSString* summary = DOLFriendlyDeviceName(dev, devices, [self locale]);
    NSString* title = [NSString stringWithFormat:@"%@%@%ld · %@",
        p == self.slot ? @"✓ " : @"", [self vtext:@"playerPrefix"], (long)p + 1, summary];
    [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
      weakSelf.slot = p;
      if (weakSelf.onModeChanged) weakSelf.onModeChanged(weakSelf.wii, weakSelf.slot);
      [weakSelf reloadSnapshot];
    }]];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:[self vtext:@"chooseController"]
      style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
    DOLVisualControllerMapperController* strong = weakSelf;
    if (!strong) return;
    [strong presentDevicePickerFromSourceView:strong->_playerButton];
  }]];
  [sheet addAction:[UIAlertAction actionWithTitle:[self vtext:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = _playerButton;
  sheet.popoverPresentationController.sourceRect = _playerButton.bounds;
  [self presentViewController:sheet animated:YES completion:nil];
}

- (void)applyRequestQueue:(NSArray<NSDictionary*>*)requests index:(NSUInteger)index anySuccess:(BOOL)anySuccess {
  if (index >= requests.count) {
    _loading = NO;
    self.view.userInteractionEnabled = YES;
    if (anySuccess) {
      UIImpactFeedbackGenerator* haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
      [haptic impactOccurred];
    }
    [self reloadSnapshot];
    return;
  }
  NSDictionary* req = requests[index];
  if (!self.applySettings || !DOLSerializeMenuRequest(req)) {
    [self applyRequestQueue:requests index:index + 1 anySuccess:anySuccess];
    return;
  }
  __weak DOLVisualControllerMapperController* weakSelf = self;
  self.applySettings(req, ^(BOOL success) {
    DOLMenuOnMain(^{
      DOLVisualControllerMapperController* strong = weakSelf;
      if (!strong) return;
      [strong applyRequestQueue:requests index:index + 1 anySuccess:(anySuccess || success)];
    });
  });
}

- (void)applyRequestsBatch:(NSArray<NSDictionary*>*)requests {
  if (_loading || !requests.count || !self.applySettings) return;
  _loading = YES;
  self.view.userInteractionEnabled = NO;
  [self applyRequestQueue:requests index:0 anySuccess:NO];
}

- (void)presentXboxSingleButtonSheetForSpec:(DOLVisualHotspotSpec*)spec {
  NSString* currentDevice =
      [self.snapshot[@"device"] isKindOfClass:NSString.class] ? self.snapshot[@"device"] : @"";
  if (self.slot > 0 && ![currentDevice hasPrefix:@"MFi/"]) {
    [self presentDevicePickerFromSourceView:_canvasView];
    return;
  }
  NSString* inputName = spec.physicalInputName;
  if (!inputName.UTF8String) return;
  const std::string target(inputName.UTF8String);
  const std::string devPrefix([self xboxDevicePrefixForExpressions].UTF8String ?: "");
  NSArray<NSDictionary*>* actions = [self availableSingleActionsForCurrentConsole];
  NSString* curSummary = [self xboxActionBadgeForInputName:inputName];
  NSString* msg = [NSString stringWithFormat:@"%@ : %@\n%@",
      [self vtext:@"current"], [curSummary isEqual:@"—"] ? [self vtext:@"unassigned"] : curSummary,
      [self vtext:@"assignActionPrompt"]];
  UIAlertController* sheet = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Xbox Series X — %@", spec.title]
      message:msg preferredStyle:UIAlertControllerStyleActionSheet];
  __weak DOLVisualControllerMapperController* weakSelf = self;

  for (NSDictionary* act in actions) {
    NSString* cid = act[@"id"];
    NSString* analogPair = act[@"analogPair"];
    NSString* curExpr = [self expressionForControlId:cid];
    if ([cid isEqual:DOLShakeAssignmentControlId()] && [curExpr isEqual:@"Mixed"]) curExpr = @"";
    const BOOL assigned = curExpr.UTF8String && DolphinControllerProfiles::ExpressionContainsInput(curExpr.UTF8String, target);
    NSString* rowTitle = assigned ? [NSString stringWithFormat:@"✓ %@", act[@"title"]] : act[@"title"];
    [sheet addAction:[UIAlertAction actionWithTitle:rowTitle style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
      DOLVisualControllerMapperController* strong = weakSelf;
      if (!strong) return;
      NSMutableArray<NSDictionary*>* batch = [NSMutableArray array];
      if (assigned) {
        // Toggle off: remove this Xbox button from the chosen action (and analog pair if any).
        const std::string next = DolphinControllerProfiles::ExpressionWithRemovedInput(curExpr.UTF8String ?: "", target);
        NSString* nextStr = [NSString stringWithUTF8String:next.c_str()] ?: @"";
        [batch addObject:[strong requestForControlId:cid expression:nextStr]];
        if (analogPair.length) {
          NSString* aExpr = [strong expressionForControlId:analogPair];
          const std::string aNext = DolphinControllerProfiles::ExpressionWithRemovedInput(aExpr.UTF8String ?: "", target);
          [batch addObject:[strong requestForControlId:analogPair expression:[NSString stringWithUTF8String:aNext.c_str()] ?: @""]];
        }
      } else {
        // Remove this Xbox button from conflicting single actions on the same controller first.
        for (NSDictionary* other in actions) {
          NSString* ocid = other[@"id"];
          if ([ocid isEqual:cid]) continue;
          NSString* oExpr = [strong expressionForControlId:ocid];
          if (oExpr.UTF8String && DolphinControllerProfiles::ExpressionContainsInput(oExpr.UTF8String, target)) {
            const std::string cleaned = DolphinControllerProfiles::ExpressionWithRemovedInput(oExpr.UTF8String, target);
            [batch addObject:[strong requestForControlId:ocid expression:[NSString stringWithUTF8String:cleaned.c_str()] ?: @""]];
          }
          NSString* oAnalog = other[@"analogPair"];
          if (oAnalog.length) {
            NSString* oaExpr = [strong expressionForControlId:oAnalog];
            if (oaExpr.UTF8String && DolphinControllerProfiles::ExpressionContainsInput(oaExpr.UTF8String, target)) {
              const std::string cleaned = DolphinControllerProfiles::ExpressionWithRemovedInput(oaExpr.UTF8String, target);
              [batch addObject:[strong requestForControlId:oAnalog expression:[NSString stringWithUTF8String:cleaned.c_str()] ?: @""]];
            }
          }
        }
        // Assign to the selected action (with > 0.25 digital threshold for LT / RT).
        const BOOL digital = [strong isDigitalControlId:cid];
        const std::string updated = DolphinControllerProfiles::ExpressionWithAddedInput(
            curExpr.UTF8String ?: "", target, devPrefix, digital);
        [batch addObject:[strong requestForControlId:cid expression:[NSString stringWithUTF8String:updated.c_str()] ?: @""]];
        if (analogPair.length) {
          NSString* aExpr = [strong expressionForControlId:analogPair];
          const std::string aUpdated = DolphinControllerProfiles::ExpressionWithAddedInput(
              aExpr.UTF8String ?: "", target, devPrefix, false);
          [batch addObject:[strong requestForControlId:analogPair expression:[NSString stringWithUTF8String:aUpdated.c_str()] ?: @""]];
        }
      }
      [strong applyRequestsBatch:batch];
    }]];
  }

  [sheet addAction:[UIAlertAction actionWithTitle:[self vtext:@"unbindXboxButton"]
      style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction* a) {
    DOLVisualControllerMapperController* strong = weakSelf;
    if (!strong) return;
    NSMutableArray<NSDictionary*>* batch = [NSMutableArray array];
    for (NSDictionary* act in actions) {
      NSString* cid = act[@"id"];
      NSString* expr = [strong expressionForControlId:cid];
      if (expr.UTF8String && DolphinControllerProfiles::ExpressionContainsInput(expr.UTF8String, target)) {
        const std::string cleaned = DolphinControllerProfiles::ExpressionWithRemovedInput(expr.UTF8String, target);
        [batch addObject:[strong requestForControlId:cid expression:[NSString stringWithUTF8String:cleaned.c_str()] ?: @""]];
      }
      NSString* analogPair = act[@"analogPair"];
      if (analogPair.length) {
        NSString* aExpr = [strong expressionForControlId:analogPair];
        if (aExpr.UTF8String && DolphinControllerProfiles::ExpressionContainsInput(aExpr.UTF8String, target)) {
          const std::string cleaned = DolphinControllerProfiles::ExpressionWithRemovedInput(aExpr.UTF8String, target);
          [batch addObject:[strong requestForControlId:analogPair expression:[NSString stringWithUTF8String:cleaned.c_str()] ?: @""]];
        }
      }
    }
    [strong applyRequestsBatch:batch];
  }]];
  [sheet addAction:[UIAlertAction actionWithTitle:[self vtext:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = _canvasView;
  sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(_canvasView.bounds), CGRectGetMidY(_canvasView.bounds), 1, 1);
  [self presentViewController:sheet animated:YES completion:nil];
}

- (void)presentXboxClusterSheetForSpec:(DOLVisualHotspotSpec*)spec {
  NSString* currentDevice =
      [self.snapshot[@"device"] isKindOfClass:NSString.class] ? self.snapshot[@"device"] : @"";
  if (self.slot > 0 && ![currentDevice hasPrefix:@"MFi/"]) {
    [self presentDevicePickerFromSourceView:_canvasView];
    return;
  }
  NSArray<NSString*>* inputs = spec.physicalClusterInputs;
  if (inputs.count != 4) return;
  const std::string devPrefix([self xboxDevicePrefixForExpressions].UTF8String ?: "");
  NSArray<NSDictionary*>* clusters = [self availableClusterActionsForCurrentConsole];
  NSString* curSummary = [self xboxClusterBadgeForInputs:inputs];
  NSString* msg = [NSString stringWithFormat:@"%@ : %@\n%@",
      [self vtext:@"current"], [curSummary isEqual:@"—"] ? [self vtext:@"unassigned"] : curSummary,
      [self vtext:@"assignClusterPrompt"]];
  UIAlertController* sheet = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Xbox Series X — %@", spec.title]
      message:msg preferredStyle:UIAlertControllerStyleActionSheet];
  __weak DOLVisualControllerMapperController* weakSelf = self;

  for (NSDictionary* cl in clusters) {
    NSArray<NSString*>* cids = cl[@"ids"];
    NSString* upExpr = [self expressionForControlId:cids[0]];
    const BOOL assigned = upExpr.UTF8String && inputs[0].UTF8String &&
        DolphinControllerProfiles::ExpressionContainsInput(upExpr.UTF8String, inputs[0].UTF8String);
    NSString* rowTitle = assigned ? [NSString stringWithFormat:@"✓ %@", cl[@"title"]] : cl[@"title"];
    [sheet addAction:[UIAlertAction actionWithTitle:rowTitle style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
      DOLVisualControllerMapperController* strong = weakSelf;
      if (!strong) return;
      NSMutableArray<NSDictionary*>* batch = [NSMutableArray array];
      for (NSUInteger i = 0; i < 4; ++i) {
        NSString* cid = cids[i];
        NSString* inName = inputs[i];
        if (!inName.UTF8String) continue;
        // Preserve iOS touch IR clauses on IR/* while replacing the physical axis cleanly.
        NSString* existing = [strong expressionForControlId:cid];
        const std::string clause = DolphinControllerProfiles::FormatPhysicalInputClause(
            inName.UTF8String, devPrefix, false, false);
        std::string finalExpr = clause;
        if ([cid hasPrefix:@"IR/"] && existing.UTF8String) {
          for (const auto& c : DolphinControllerProfiles::SplitOrClauses(existing.UTF8String)) {
            if (c.find("iOS/") != std::string::npos) {
              finalExpr = "(" + clause + ") | " + c;
              break;
            }
          }
        }
        [batch addObject:[strong requestForControlId:cid expression:[NSString stringWithUTF8String:finalExpr.c_str()] ?: @""]];
      }
      [strong applyRequestsBatch:batch];
    }]];
  }

  [sheet addAction:[UIAlertAction actionWithTitle:[self vtext:@"unbindXboxButton"]
      style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction* a) {
    DOLVisualControllerMapperController* strong = weakSelf;
    if (!strong) return;
    NSMutableArray<NSDictionary*>* batch = [NSMutableArray array];
    for (NSDictionary* cl in clusters) {
      NSArray<NSString*>* cids = cl[@"ids"];
      for (NSUInteger i = 0; i < 4; ++i) {
        NSString* expr = [strong expressionForControlId:cids[i]];
        if (expr.UTF8String && inputs[i].UTF8String &&
            DolphinControllerProfiles::ExpressionContainsInput(expr.UTF8String, inputs[i].UTF8String)) {
          const std::string cleaned = DolphinControllerProfiles::ExpressionWithRemovedInput(
              expr.UTF8String, inputs[i].UTF8String);
          [batch addObject:[strong requestForControlId:cids[i] expression:[NSString stringWithUTF8String:cleaned.c_str()] ?: @""]];
        }
      }
    }
    [strong applyRequestsBatch:batch];
  }]];
  [sheet addAction:[UIAlertAction actionWithTitle:[self vtext:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = _canvasView;
  sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(_canvasView.bounds), CGRectGetMidY(_canvasView.bounds), 1, 1);
  [self presentViewController:sheet animated:YES completion:nil];
}

- (void)handleTapHotspot:(DOLVisualHotspotSpec*)spec {
  if (_loading || self.presentedViewController) return;
  if (_xboxVisualMode) {
    if (spec.physicalInputName.length) {
      [self presentXboxSingleButtonSheetForSpec:spec];
      return;
    }
    if (spec.physicalClusterInputs.count == 4) {
      [self presentXboxClusterSheetForSpec:spec];
      return;
    }
  }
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
  // Listen exclusively to the physical controller assigned to the selected player slot.
  GCController* gc = [self assignedGCControllerForSelectedSlot];
  if (!gc) return pressed;
  {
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
  // Never fall back to MFi/0/... (Player 1) when another player slot is selected:
  // unqualified tokens always resolve against the selected player's own DefaultDevice.
  NSString* token = [NSString stringWithFormat:@"`%@`", inputName];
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
  if (_inputCaptureSuspended) {
    _inputCaptureSuspended = NO;
    [RBMenuGamepadNavigator endInputCaptureSuspension];
  }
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
  // Listen strictly to this player's assigned controller — never hijack Player 1's controller.
  GCController* assignedController = [self assignedGCControllerForSelectedSlot];
  const BOOL hasLiveController = (assignedController != nil);
  NSString* promptText = hasLiveController
      ? [self vtext:@"pressPrompt"]
      : (self.slot > 0 ? [self vtext:@"assignDeviceFirst"] : [self vtext:@"noGamepadPrompt"]);
  NSString* message = [NSString stringWithFormat:@"%@ : %@\n\n%@",
      [self vtext:@"current"], currentFriendly, promptText];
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
  if (!hasLiveController && self.slot > 0) {
    [alert addAction:[UIAlertAction actionWithTitle:[self vtext:@"chooseController"]
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
      DOLVisualControllerMapperController* strong = weakSelf;
      if (!strong) return;
      [strong stopListeningForInput];
      [strong presentDevicePickerFromSourceView:strong->_statusLabel];
    }]];
  }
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
    if (!_inputCaptureSuspended) {
      _inputCaptureSuspended = YES;
      [RBMenuGamepadNavigator beginInputCaptureSuspension];
    }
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
  NSMutableArray* keys = [NSMutableArray arrayWithArray:@[@"graphics", @"hacks", @"internalSettings", @"cheats", @"controls", @"console"]];
  if (self.openTextureSettings) [keys insertObject:@"textures" atIndex:[keys indexOfObject:@"cheats"] + 1];
  // Build 484: the touch controls page follows Controls when the session offers the editor.
  if (self.openTouchEditor) [keys insertObject:@"touchControls" atIndex:[keys indexOfObject:@"controls"] + 1];
  if (self.openNetPlay) [keys insertObject:@"netplay" atIndex:[keys indexOfObject:@"console"] + 1];
  if (self.makeTranslationSettings) [keys insertObject:@"translation" atIndex:[keys indexOfObject:@"console"] + 1];
  if (self.makeAchievementsList) [keys insertObject:@"achievements" atIndex:[keys indexOfObject:@"console"] + 1];
  if (self.stateActionsAvailable) [keys addObjectsFromArray:@[@"saveState", @"loadState"]];
  if (self.readRecording) [keys addObject:@"recording"];
  [keys addObjectsFromArray:@[@"resume", @"quit"]];
  return keys;
}

- (NSString*)text:(NSString*)key {
  if ([key isEqual:@"downloadGecko"]) return NeoCheatText(@"downloadCatalogs",self.labels[@"__locale"]);
  if ([key isEqual:@"internalSettings"]) return DOLInternalSettingsText(@"menuTitle", self.labels[@"__locale"]);
  if ([key isEqual:@"textures"]) return DOLTextureText(@"title", self.labels[@"__locale"]);
  // Build 484 texts come from TouchLayoutLocale (Dart), prefixed "touch.".
  if ([key isEqual:@"touchControls"]) return self.labels[@"touch.touchControls"] ?: @"Touch controls";
  if ([key isEqual:@"netplay"]) return self.labels[@"netplay.title"] ?: @"Netplay";
  if ([key isEqual:@"translation"]) return RBTranslationMenuTitle(self.labels[@"__locale"]);
  if ([key isEqual:@"achievements"]) return self.achievementsTitle.length ? self.achievementsTitle : @"Achievements";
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
  list.readState=^(void (^done)(NSDictionary*)){
    DolphinSessionMenu* menu=weakSelf;
    if(!menu || !menu.readCheats){done(@{});return;}
    menu.readCheats(^(NSDictionary* state){done([menu directCheatState:state]);});
  };
  list.accepts=^BOOL(NSDictionary* program){return bool(NeoUnifiedNativeProgram(program,NO));};
  list.install=^(NSDictionary* game,NSArray* programs,void (^done)(NSDictionary*,NSError*)) {
    DolphinSessionMenu* menu=weakSelf;if(!menu || !menu.readCheats || !menu.performCheatCommand){done(nil,NeoUnifiedNativeError(nil,locale));return;}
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
    DolphinSessionMenu* menu=weakSelf;if(!menu || !menu.readCheats || !menu.performCheatCommand){done(NO);return;}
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
    DolphinSessionMenu* menu=weakSelf;
    if(!menu || !menu.readCheats || !menu.performCheatCommand)return;
    menu.readCheats(^(NSDictionary* state){DOLMenuOnMain(^{
      if(![state[@"available"] boolValue] || [state[@"hardcore"] boolValue])return;
      DOLManualCheatEditor* editor=[DOLManualCheatEditor new];editor.ps2=NO;editor.localeIdentifier=menu.labels[@"__locale"];
      editor.identity=state;editor.openDocumentOnAppear=YES;editor.importMode=YES;
      editor.saveCheat=^(NSDictionary* value,void (^done)(NSDictionary*)){
        NSMutableDictionary* request=value ? [value mutableCopy] : [NSMutableDictionary dictionary];
        request[@"kind"]=@"import";
        menu.performCheatCommand(request,^(BOOL ok,NSDictionary* result){done(result ?: NeoCheatFailure(@"writeFailed"));});
      };
      [presenter.navigationController pushViewController:editor animated:YES];
    });});
  };
  UIBarButtonItem* resumeItem = [[UIBarButtonItem alloc]
      initWithPrimaryAction:[UIAction actionWithTitle:[self text:@"resume"] image:nil identifier:nil handler:^(__unused UIAction* action) {
        [weakSelf resumePressed];
      }]];
  resumeItem.style = UIBarButtonItemStyleDone;
  UIBarButtonItem* nativeCheatsItem = [[UIBarButtonItem alloc]
      initWithPrimaryAction:[UIAction actionWithTitle:DOLUnifiedCatalogMenuText(@"nativeCheatsBtn", locale) image:nil identifier:nil handler:^(__unused UIAction* action) {
        DolphinSessionMenu* menu = weakSelf;
        if (!menu || !menu.navigationController) return;
        DolphinSessionMenu* nativePage = [menu child:DOLMenuCheats title:[menu text:@"cheats"]];
        [menu.navigationController pushViewController:nativePage animated:YES];
      }]];
  nativeCheatsItem.accessibilityIdentifier = @"dolphinNativeCheatsButton";
  list.navigationItem.rightBarButtonItems = @[resumeItem, nativeCheatsItem];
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
    if (weakSelf.returnPage) weakSelf.returnPage.slot = newSlot;
    if (weakSelf.onSlotChanged) weakSelf.onSlotChanged(newSlot);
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
  if (self.page == DOLMenuConsole || self.page == DOLMenuGraphics || self.page == DOLMenuHacks || self.page == DOLMenuControls || self.page == DOLMenuInternalSettings)
    [self reloadSettings];
  if (self.page == DOLMenuCheats) [self reloadCheats];
  if (self.page == DOLMenuTouchControls) [self.tableView reloadData];
  if (self.page == DOLMenuSkins && self.readSkinChoices) {
    self.choices = self.readSkinChoices() ?: @[];
    [self.tableView reloadData];
  }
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
  child.onSlotChanged = self.onSlotChanged;
  child.snapshot = self.snapshot;
  child.readSettings = self.readSettings;
  child.applySettings = self.applySettings;
  child.openDisplaySettings = self.openDisplaySettings;
  child.openShaderSettings = self.openShaderSettings;
  child.openTextureSettings = self.openTextureSettings;
  child.openTouchEditor = self.openTouchEditor;
  child.readTouchHideWithController = self.readTouchHideWithController;
  child.setTouchHideWithController = self.setTouchHideWithController;
  child.readTouchHapticsEnabled = self.readTouchHapticsEnabled;
  child.setTouchHapticsEnabled = self.setTouchHapticsEnabled;
  child.readSkinChoices = self.readSkinChoices;
  child.applySkinChoice = self.applySkinChoice;
  child.openNetPlay = self.openNetPlay;
  child.readNetPlayButtonHidden = self.readNetPlayButtonHidden;
  child.setNetPlayButtonHidden = self.setNetPlayButtonHidden;
  child.makeTranslationSettings = self.makeTranslationSettings;
  child.readTranslationSummary = self.readTranslationSummary;
  child.achievementsTitle = self.achievementsTitle;
  child.makeAchievementsList = self.makeAchievementsList;
  child.readAchievementsSummary = self.readAchievementsSummary;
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
  if (self.page == DOLMenuInternalSettings) {
    NSDictionary* internal = [self.snapshot[@"internal"] isKindOfClass:NSDictionary.class] ? self.snapshot[@"internal"] : nil;
    if (!internal) return 1;
    return [internal[@"restartNeeded"] boolValue] ? 5 : 4;
  }
  if (self.page != DOLMenuControls) return 1;
  return [self bindingsSection] + 1;
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  switch (self.page) {
    case DOLMenuRoot: return self.rootKeys.count;
    case DOLMenuRecording: return 2;
    case DOLMenuTouchControls:
      return 2 + ((self.readTouchHapticsEnabled && self.setTouchHapticsEnabled) ? 1 : 0) +
             ((self.readSkinChoices && self.applySkinChoice) ? 1 : 0);
    case DOLMenuSkins: return self.choices.count;
    case DOLMenuNetPlay: return 2;
    case DOLMenuSaveStates:
    case DOLMenuLoadStates: return [self.snapshot[@"slots"] count];
    case DOLMenuConsole: return self.snapshot ? 2 : 0;
    case DOLMenuGraphics:
      if (!self.snapshot) return 0;
      if (section == 1) return 2;
      return 4 + (self.openDisplaySettings?1:0) + (self.openShaderSettings?1:0) + (self.openTextureSettings?1:0);
    case DOLMenuHacks: return self.snapshot ? 8 : 0;
    case DOLMenuInternalSettings: {
      NSDictionary* internal = [self.snapshot[@"internal"] isKindOfClass:NSDictionary.class] ? self.snapshot[@"internal"] : nil;
      if (!internal) return 0;
      if (section == 0) return 3;
      if (section == 1) return 7;
      if (section == 2) return 14;
      if (section == 3) return 4;
      return 1;
    }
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
  if (self.page == DOLMenuInternalSettings && [self.snapshot[@"internal"] isKindOfClass:NSDictionary.class]) {
    NSString* locale = self.labels[@"__locale"];
    if (section == 0) return DOLInternalSettingsText(@"secStatus", locale);
    if (section == 1) return DOLInternalSettingsText(@"secCore", locale);
    if (section == 2) return DOLInternalSettingsText(@"secGraphics", locale);
    if (section == 3) return DOLInternalSettingsText(@"secAudio", locale);
    if (section == 4) return DOLInternalSettingsText(@"secRestart", locale);
  }
  if (self.page == DOLMenuControls && section == [self bindingsSection]) return [self text:@"bindings"];
  return nil;
}

- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
  if (self.page == DOLMenuGraphics) {
    return section == 1 ? DOLMetalFXText(@"help", self.labels[@"__locale"]) : [self text:@"graphicsHelp"];
  }
  if (self.page == DOLMenuHacks) return [self text:@"hacksHelp"];
  if (self.page == DOLMenuInternalSettings && [self.snapshot[@"internal"] isKindOfClass:NSDictionary.class]) {
    NSString* locale = self.labels[@"__locale"];
    if (section == 1) return DOLInternalSettingsText(@"footerCore", locale);
    if (section == 2) return DOLInternalSettingsText(@"footerGraphics", locale);
    if (section == 3) return DOLInternalSettingsText(@"footerAudio", locale);
    return nil;
  }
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
  if (self.page == DOLMenuSkins)
    return DOLUnifiedCatalogMenuText(@"skinFooter", self.labels[@"__locale"]);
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
      @"internalSettings": @"cpu",
      @"cheats": @"bolt.shield",
      @"textures": @"photo.on.rectangle.angled",
      @"controls": @"gamecontroller",
      @"touchControls": @"hand.tap",
      @"console": @"gearshape.2",
      @"translation": @"translate",
      @"saveState": @"square.and.arrow.down",
      @"loadState": @"square.and.arrow.up",
      @"achievements": @"trophy",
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
    if ([key isEqual:@"internalSettings"]) {
      cell.detailTextLabel.text = DOLInternalSettingsText(@"menuSubtitle", self.labels[@"__locale"]);
      cell.accessibilityIdentifier = @"dolphin.menu.internalSettings";
    }
    if ([key isEqual:@"textures"]) {
      cell.detailTextLabel.text = DOLUnifiedCatalogMenuText(@"hdTexturesDetail", self.labels[@"__locale"]);
      cell.accessibilityIdentifier = @"dolphin.menu.hdTextures";
    }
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
    if ([key isEqual:@"achievements"]) {
      cell.detailTextLabel.text = self.readAchievementsSummary ? self.readAchievementsSummary() : nil;
      cell.accessibilityIdentifier = @"dolphin.menu.achievements";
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
    const BOOL hasHapticsRow = self.readTouchHapticsEnabled && self.setTouchHapticsEnabled;
    if (row == 0) {
      cell.textLabel.text = self.labels[@"touch.editTouchControls"] ?: @"Edit touch controls";
      cell.detailTextLabel.text = self.labels[@"touch.editTouchControlsDetail"];
      cell.imageView.image = [UIImage systemImageNamed:@"slider.horizontal.3"];
      cell.accessibilityIdentifier = @"dolphin.menu.editTouchControls";
    } else if (row == 1) {
      const BOOL hide = self.readTouchHideWithController ? self.readTouchHideWithController() : YES;
      cell.textLabel.text = self.labels[@"touch.hideWithController"] ?: @"Hide touch controls when a controller is connected";
      cell.detailTextLabel.text = [self text:hide ? @"on" : @"off"];
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.accessibilityIdentifier = @"dolphin.menu.hideTouchWithController";
    } else if (row == 2 && hasHapticsRow) {
      NSString* locale = self.labels[@"__locale"];
      const BOOL enabled = self.readTouchHapticsEnabled();
      cell.textLabel.text = DOLUnifiedCatalogMenuText(@"touchHapticsRow", locale);
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@",
          [self text:enabled ? @"on" : @"off"],
          DOLUnifiedCatalogMenuText(@"touchHapticsDetail", locale)];
      cell.imageView.image = [UIImage systemImageNamed:@"iphone.radiowaves.left.and.right"];
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.accessibilityIdentifier = @"dolphin.menu.touchHaptics";
    } else {
      NSString* locale = self.labels[@"__locale"];
      NSArray<NSDictionary*>* skinChoices = self.readSkinChoices ? (self.readSkinChoices() ?: @[]) : @[];
      NSString* activeTitle = nil;
      for (NSDictionary* item in skinChoices) {
        if ([item[@"selected"] boolValue]) {
          activeTitle = [item[@"id"] isEqual:@"default"]
              ? DOLUnifiedCatalogMenuText(@"skinDefault", locale)
              : ([item[@"title"] isKindOfClass:NSString.class] ? item[@"title"] : nil);
          break;
        }
      }
      cell.textLabel.text = DOLUnifiedCatalogMenuText(@"skinRow", locale);
      cell.detailTextLabel.text = skinChoices.count > 1
          ? (activeTitle ?: DOLUnifiedCatalogMenuText(@"skinDefault", locale))
          : DOLUnifiedCatalogMenuText(@"skinNoneInstalled", locale);
      cell.imageView.image = [UIImage systemImageNamed:@"paintpalette"];
      cell.accessibilityIdentifier = @"dolphin.menu.controllerSkin";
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
  } else if (self.page == DOLMenuInternalSettings) {
    NSString* locale = self.labels[@"__locale"] ?: @"en";
    NSDictionary* internal = [self.snapshot[@"internal"] isKindOfClass:NSDictionary.class] ? self.snapshot[@"internal"] : @{};
    NSString* onLabel = self.labels[@"on"] ?: DOLPacingText(@"on", locale);
    NSString* offLabel = self.labels[@"off"] ?: DOLPacingText(@"off", locale);
    const BOOL hardcore = [internal[@"hardcoreEnforced"] boolValue];
    if (indexPath.section == 0) {
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.selectionStyle = UITableViewCellSelectionStyleNone;
      if (row == 0) {
        NSString* cpu = [internal[@"cpuCore"] isKindOfClass:NSString.class] ? internal[@"cpuCore"] : @"—";
        const BOOL dcActive = [internal[@"dualCoreActive"] boolValue];
        NSString* mode = DOLInternalSettingsText(dcActive ? @"dualCoreActive" : @"singleCoreActive", locale);
        cell.textLabel.text = DOLInternalSettingsText(@"statusCpu", locale);
        cell.detailTextLabel.text = hardcore && !dcActive
            ? [NSString stringWithFormat:@"%@ · %@ · %@", cpu, mode, DOLInternalSettingsText(@"hardcoreLocked", locale)]
            : [NSString stringWithFormat:@"%@ · %@", cpu, mode];
        cell.accessibilityIdentifier = @"dolphin.internal.statusCpu";
      } else if (row == 1) {
        NSString* api = [internal[@"metalApi"] isKindOfClass:NSString.class] ? internal[@"metalApi"] : @"Metal";
        const NSInteger rw = [internal[@"renderWidth"] integerValue];
        const NSInteger rh = [internal[@"renderHeight"] integerValue];
        const NSInteger scale = [internal[@"efbScale"] integerValue];
        cell.textLabel.text = DOLInternalSettingsText(@"statusGfx", locale);
        if (rw > 0 && rh > 0) {
          cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %ld×%ld (%ld×)", api, (long)rw, (long)rh, (long)scale];
        } else {
          cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %ld×", api, (long)scale];
        }
        cell.accessibilityIdentifier = @"dolphin.internal.statusGfx";
      } else {
        NSString* ver = [internal[@"dolphinVersion"] isKindOfClass:NSString.class] ? internal[@"dolphinVersion"] : @"Dolphin";
        NSString* gid = [internal[@"gameId"] isKindOfClass:NSString.class] ? internal[@"gameId"] : @"";
        cell.textLabel.text = DOLInternalSettingsText(@"statusVersion", locale);
        cell.detailTextLabel.text = gid.length ? [NSString stringWithFormat:@"%@ · %@", ver, gid] : ver;
        cell.accessibilityIdentifier = @"dolphin.internal.statusVersion";
      }
    } else if (indexPath.section == 1) {
      if (row == 0) {
        const BOOL dc = [internal[@"dualCore"] boolValue];
        const BOOL dcActive = [internal[@"dualCoreActive"] boolValue];
        cell.textLabel.text = DOLInternalSettingsText(@"dualCore", locale);
        if (hardcore) {
          cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", offLabel, DOLInternalSettingsText(@"hardcoreLocked", locale)];
          cell.textLabel.textColor = UIColor.secondaryLabelColor;
          cell.selectionStyle = UITableViewCellSelectionStyleNone;
          cell.accessoryType = UITableViewCellAccessoryNone;
          cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
        } else if (dc != dcActive) {
          cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", dc ? onLabel : offLabel, DOLInternalSettingsText(@"restartHint", locale)];
        } else {
          cell.detailTextLabel.text = dc ? onLabel : offLabel;
        }
        cell.accessibilityIdentifier = @"dolphin.internal.dualCore";
      } else if (row == 1) {
        cell.textLabel.text = DOLInternalSettingsText(@"syncGpu", locale);
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@",
            [internal[@"syncGpu"] boolValue] ? onLabel : offLabel, DOLInternalSettingsText(@"restartHint", locale)];
      } else if (row == 2) {
        cell.textLabel.text = DOLInternalSettingsText(@"syncOnSkipIdle", locale);
        cell.detailTextLabel.text = [internal[@"syncOnSkipIdle"] boolValue] ? onLabel : offLabel;
      } else if (row == 3) {
        const NSInteger pct = [internal[@"cpuClockPercent"] integerValue];
        cell.textLabel.text = DOLInternalSettingsText(@"cpuClock", locale);
        cell.detailTextLabel.text = (pct == 0 || pct == 100)
            ? DOLInternalSettingsText(@"default100", locale)
            : [NSString stringWithFormat:@"%ld %%", (long)pct];
      } else if (row == 4) {
        const NSInteger pct = [internal[@"emulationSpeedPercent"] integerValue];
        cell.textLabel.text = DOLInternalSettingsText(@"emulationSpeed", locale);
        cell.detailTextLabel.text = pct <= 0
            ? DOLInternalSettingsText(@"unlimited", locale)
            : [NSString stringWithFormat:@"%ld %%", (long)pct];
      } else if (row == 5) {
        cell.textLabel.text = DOLInternalSettingsText(@"fastDiscSpeed", locale);
        cell.detailTextLabel.text = [internal[@"fastDiscSpeed"] boolValue] ? onLabel : offLabel;
      } else {
        cell.textLabel.text = DOLInternalSettingsText(@"mmu", locale);
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@",
            [internal[@"mmu"] boolValue] ? onLabel : offLabel, DOLInternalSettingsText(@"restartHint", locale)];
      }
    } else if (indexPath.section == 2) {
      if (row == 0) {
        const NSInteger sm = [internal[@"shaderCompilationMode"] integerValue];
        NSArray<NSString*>* modeKeys = @[@"shaderSync", @"shaderUberExcl", @"shaderUberHybrid", @"shaderSkip"];
        NSString* mKey = (sm >= 0 && sm < (NSInteger)modeKeys.count) ? modeKeys[sm] : @"shaderSync";
        cell.textLabel.text = DOLInternalSettingsText(@"shaderMode", locale);
        cell.detailTextLabel.text = DOLInternalSettingsText(mKey, locale);
      } else if (row == 1) {
        const NSInteger msaa = [internal[@"msaa"] integerValue];
        cell.textLabel.text = DOLInternalSettingsText(@"msaa", locale);
        cell.detailTextLabel.text = msaa > 1 ? [NSString stringWithFormat:@"%ld× MSAA", (long)msaa] : [NSString stringWithFormat:@"%@ (1×)", offLabel];
      } else {
        NSArray<NSString*>* gfxTitleKeys = @[
          @"ssaa", @"gpuTexDecode", @"backendMT", @"forceTrueColor", @"pixelLighting",
          @"copyEfbScaled", @"immediateXfb", @"skipDupXfbs", @"fastTexSampling",
          @"disableCopyFilter", @"disableFog", @"widescreenHack",
        ];
        NSArray<NSString*>* gfxSnapKeys = @[
          @"ssaa", @"gpuTextureDecoding", @"backendMultithreading", @"forceTrueColor", @"pixelLighting",
          @"copyEfbScaled", @"immediateXfb", @"skipDuplicateXfbs", @"fastTextureSampling",
          @"disableCopyFilter", @"disableFog", @"widescreenHack",
        ];
        const NSInteger idx = row - 2;
        cell.textLabel.text = DOLInternalSettingsText(gfxTitleKeys[idx], locale);
        cell.detailTextLabel.text = [internal[gfxSnapKeys[idx]] boolValue] ? onLabel : offLabel;
      }
    } else if (indexPath.section == 3) {
      if (row == 0) {
        const BOOL hle = [internal[@"dspHle"] boolValue];
        cell.textLabel.text = DOLInternalSettingsText(@"dspHle", locale);
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@",
            DOLInternalSettingsText(hle ? @"dspHleVal" : @"dspLleVal", locale),
            DOLInternalSettingsText(@"restartHint", locale)];
      } else if (row == 1) {
        cell.textLabel.text = DOLInternalSettingsText(@"audioFillGaps", locale);
        cell.detailTextLabel.text = [internal[@"audioFillGaps"] boolValue] ? onLabel : offLabel;
      } else if (row == 2) {
        const NSInteger vol = [internal[@"audioVolume"] integerValue];
        cell.textLabel.text = DOLInternalSettingsText(@"audioVolume", locale);
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld %%", (long)vol];
      } else {
        cell.textLabel.text = DOLInternalSettingsText(@"audioMuted", locale);
        cell.detailTextLabel.text = [internal[@"audioMuted"] boolValue] ? onLabel : offLabel;
      }
    } else {
      cell.textLabel.text = [self text:@"restart"];
      cell.detailTextLabel.text = DOLInternalSettingsText(@"restartHint", locale);
      cell.textLabel.textColor = UIColor.systemOrangeColor;
      cell.imageView.image = [UIImage systemImageNamed:@"arrow.clockwise"];
      cell.imageView.tintColor = UIColor.systemOrangeColor;
    }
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
      if (row == 2) {
        NSString* rawDev = [self.snapshot[@"device"] isKindOfClass:NSString.class] ? self.snapshot[@"device"] : @"";
        NSArray* devs = [self.snapshot[@"devices"] isKindOfClass:NSArray.class] ? self.snapshot[@"devices"] : @[];
        cell.detailTextLabel.text = DOLFriendlyDeviceName(rawDev, devs, self.labels[@"__locale"]);
      }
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
    if (row == 0) {
      cell.textLabel.text = [self text:@"clearBinding"];
    } else {
      NSDictionary* devEntry = self.snapshot[@"devices"][row - 1];
      NSString* rawName = [devEntry[@"name"] isKindOfClass:NSString.class] ? devEntry[@"name"] : @"";
      NSArray* allDevs = [self.snapshot[@"devices"] isKindOfClass:NSArray.class] ? self.snapshot[@"devices"] : @[];
      cell.textLabel.text = DOLFriendlyDeviceName(rawName, allDevs, self.labels[@"__locale"]);
      NSInteger assignedSlot = [devEntry[@"assignedSlot"] isKindOfClass:NSNumber.class]
          ? [devEntry[@"assignedSlot"] integerValue] : -1;
      if (assignedSlot >= 0 && assignedSlot <= 3) {
        NSString* pPrefix = DOLVisualMapperText(@"playerPrefix", self.labels[@"__locale"]);
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%ld · %@", pPrefix, (long)assignedSlot + 1, rawName];
      } else {
        cell.detailTextLabel.text = rawName;
      }
    }
  } else {
    NSDictionary* choice = self.choices[row];
    cell.textLabel.text = (self.page == DOLMenuSkins && [choice[@"id"] isEqual:@"default"])
        ? DOLUnifiedCatalogMenuText(@"skinDefault", self.labels[@"__locale"])
        : (choice[@"title"] ?: choice[@"name"]);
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
    if ([key isEqual:@"textures"]) {
      if (self.openTextureSettings) self.openTextureSettings();
      return;
    }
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
    if ([key isEqual:@"achievements"]) {
      UIViewController* vc = self.makeAchievementsList ? self.makeAchievementsList() : nil;
      if (vc) [self.navigationController pushViewController:vc animated:YES];
      return;
    }
    DOLMenuPage page = [key isEqual:@"graphics"] ? DOLMenuGraphics :
        [key isEqual:@"hacks"] ? DOLMenuHacks :
        [key isEqual:@"internalSettings"] ? DOLMenuInternalSettings :
        [key isEqual:@"cheats"] ? DOLMenuCheats :
        [key isEqual:@"controls"] ? DOLMenuControls :
        [key isEqual:@"console"] ? DOLMenuConsole :
        [key isEqual:@"saveState"] ? DOLMenuSaveStates :
        [key isEqual:@"loadState"] ? DOLMenuLoadStates : DOLMenuRecording;
    DolphinSessionMenu* child = [self child:page title:[self text:key]];
    if (page == DOLMenuControls) child.returnPage = self;
    [self.navigationController pushViewController:child animated:YES];
  } else if (self.page == DOLMenuNetPlay) {
    if (row == 0) {
      if (self.openNetPlay) self.openNetPlay();
    } else if (self.setNetPlayButtonHidden) {
      const BOOL hidden = self.readNetPlayButtonHidden ? self.readNetPlayButtonHidden() : NO;
      self.setNetPlayButtonHidden(!hidden);
      [tableView reloadData];
    }
  } else if (self.page == DOLMenuTouchControls) {
    const BOOL hasHapticsRow = self.readTouchHapticsEnabled && self.setTouchHapticsEnabled;
    if (row == 0) {
      if (self.openTouchEditor) self.openTouchEditor();
    } else if (row == 1) {
      if (self.setTouchHideWithController) {
        const BOOL hide = self.readTouchHideWithController ? self.readTouchHideWithController() : YES;
        self.setTouchHideWithController(!hide);
        [tableView reloadData];
      }
    } else if (row == 2 && hasHapticsRow) {
      const BOOL enabled = self.readTouchHapticsEnabled();
      self.setTouchHapticsEnabled(!enabled);
      [tableView reloadData];
    } else if (self.readSkinChoices && self.applySkinChoice) {
      NSString* locale = self.labels[@"__locale"];
      DolphinSessionMenu* child = [self child:DOLMenuSkins title:DOLUnifiedCatalogMenuText(@"skinRow", locale)];
      child.choices = self.readSkinChoices() ?: @[];
      [self.navigationController pushViewController:child animated:YES];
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
  } else if (self.page == DOLMenuInternalSettings) {
    NSDictionary* internal = [self.snapshot[@"internal"] isKindOfClass:NSDictionary.class] ? self.snapshot[@"internal"] : nil;
    if (!internal) return;
    if (indexPath.section == 0) return;
    if (indexPath.section == 4) { [self confirmRestart]; return; }
    NSString* locale = self.labels[@"__locale"] ?: @"en";
    NSString* onLabel = self.labels[@"on"] ?: DOLPacingText(@"on", locale);
    NSString* offLabel = self.labels[@"off"] ?: DOLPacingText(@"off", locale);
    const BOOL hardcore = [internal[@"hardcoreEnforced"] boolValue];
    NSString* title = @"";
    NSMutableArray* choices = [NSMutableArray array];
    auto addBoolChoices = ^(NSString* kind, NSString* key, BOOL current, BOOL boolPayload) {
      [choices addObject:@{@"title": offLabel, @"selected": @(!current),
        @"request": @{@"kind": kind, @"key": key, @"value": boolPayload ? @NO : @0}}];
      [choices addObject:@{@"title": onLabel, @"selected": @(current),
        @"request": @{@"kind": kind, @"key": key, @"value": boolPayload ? @YES : @1}}];
    };
    if (indexPath.section == 1) {
      if (row == 0) {
        if (hardcore) return;
        title = DOLInternalSettingsText(@"dualCore", locale);
        addBoolChoices(@"core", @"dualCore", [internal[@"dualCore"] boolValue], NO);
      } else if (row == 1) {
        title = DOLInternalSettingsText(@"syncGpu", locale);
        addBoolChoices(@"core", @"syncGpu", [internal[@"syncGpu"] boolValue], NO);
      } else if (row == 2) {
        title = DOLInternalSettingsText(@"syncOnSkipIdle", locale);
        addBoolChoices(@"core", @"syncOnSkipIdle", [internal[@"syncOnSkipIdle"] boolValue], NO);
      } else if (row == 3) {
        title = DOLInternalSettingsText(@"cpuClock", locale);
        const NSInteger cur = [internal[@"cpuClockPercent"] integerValue];
        NSArray<NSNumber*>* vals = @[@0, @50, @60, @75, @125, @150, @200, @300];
        for (NSNumber* v in vals) {
          const NSInteger iv = v.integerValue;
          const BOOL blocked = hardcore && iv > 0 && iv < 100;
          const BOOL sel = (iv == 0) ? (cur == 0 || cur == 100) : (cur == iv);
          NSMutableDictionary* entry = [@{
            @"title": iv == 0 ? DOLInternalSettingsText(@"default100", locale) : [NSString stringWithFormat:@"%ld %%", (long)iv],
            @"selected": @(sel),
            @"disabled": @(blocked),
            @"request": @{@"kind": @"core", @"key": @"cpuClockPercent", @"value": v},
          } mutableCopy];
          if (blocked) entry[@"subtitle"] = DOLInternalSettingsText(@"hardcoreLocked", locale);
          [choices addObject:entry];
        }
      } else if (row == 4) {
        title = DOLInternalSettingsText(@"emulationSpeed", locale);
        const NSInteger cur = [internal[@"emulationSpeedPercent"] integerValue];
        NSArray<NSNumber*>* vals = @[@100, @50, @75, @125, @150, @200, @0];
        for (NSNumber* v in vals) {
          const NSInteger iv = v.integerValue;
          const BOOL blocked = hardcore && iv > 0 && iv < 100;
          NSMutableDictionary* entry = [@{
            @"title": iv == 0 ? DOLInternalSettingsText(@"unlimited", locale) : [NSString stringWithFormat:@"%ld %%", (long)iv],
            @"selected": @(cur == iv),
            @"disabled": @(blocked),
            @"request": @{@"kind": @"core", @"key": @"emulationSpeedPercent", @"value": v},
          } mutableCopy];
          if (blocked) entry[@"subtitle"] = DOLInternalSettingsText(@"hardcoreLocked", locale);
          [choices addObject:entry];
        }
      } else if (row == 5) {
        title = DOLInternalSettingsText(@"fastDiscSpeed", locale);
        addBoolChoices(@"core", @"fastDiscSpeed", [internal[@"fastDiscSpeed"] boolValue], NO);
      } else {
        title = DOLInternalSettingsText(@"mmu", locale);
        addBoolChoices(@"core", @"mmu", [internal[@"mmu"] boolValue], NO);
      }
    } else if (indexPath.section == 2) {
      if (row == 0) {
        title = DOLInternalSettingsText(@"shaderMode", locale);
        const NSInteger cur = [internal[@"shaderCompilationMode"] integerValue];
        NSArray<NSString*>* modeKeys = @[@"shaderSync", @"shaderUberExcl", @"shaderUberHybrid", @"shaderSkip"];
        for (NSInteger i = 0; i < (NSInteger)modeKeys.count; ++i) {
          [choices addObject:@{
            @"title": DOLInternalSettingsText(modeKeys[i], locale),
            @"selected": @(cur == i),
            @"request": @{@"kind": @"graphics", @"key": @"shaderCompilationMode", @"value": @(i)},
          }];
        }
      } else if (row == 1) {
        title = DOLInternalSettingsText(@"msaa", locale);
        const NSInteger cur = [internal[@"msaa"] integerValue];
        NSArray<NSNumber*>* vals = @[@1, @2, @4];
        NSArray<NSString*>* titles = @[[NSString stringWithFormat:@"%@ (1×)", offLabel], @"2× MSAA", @"4× MSAA"];
        for (NSUInteger i = 0; i < vals.count; ++i) {
          [choices addObject:@{
            @"title": titles[i],
            @"selected": @(cur == vals[i].integerValue),
            @"request": @{@"kind": @"graphics", @"key": @"msaa", @"value": vals[i]},
          }];
        }
      } else {
        NSArray<NSString*>* gfxTitleKeys = @[
          @"ssaa", @"gpuTexDecode", @"backendMT", @"forceTrueColor", @"pixelLighting",
          @"copyEfbScaled", @"immediateXfb", @"skipDupXfbs", @"fastTexSampling",
          @"disableCopyFilter", @"disableFog", @"widescreenHack",
        ];
        NSArray<NSString*>* gfxSnapKeys = @[
          @"ssaa", @"gpuTextureDecoding", @"backendMultithreading", @"forceTrueColor", @"pixelLighting",
          @"copyEfbScaled", @"immediateXfb", @"skipDuplicateXfbs", @"fastTextureSampling",
          @"disableCopyFilter", @"disableFog", @"widescreenHack",
        ];
        NSArray<NSNumber*>* isHackFlags = @[
          @NO, @NO, @NO, @NO, @NO,
          @YES, @YES, @YES, @YES,
          @NO, @NO, @NO,
        ];
        const NSInteger idx = row - 2;
        title = DOLInternalSettingsText(gfxTitleKeys[idx], locale);
        const BOOL isHack = [isHackFlags[idx] boolValue];
        addBoolChoices(isHack ? @"hack" : @"graphics", gfxSnapKeys[idx], [internal[gfxSnapKeys[idx]] boolValue], isHack);
      }
    } else if (indexPath.section == 3) {
      if (row == 0) {
        title = DOLInternalSettingsText(@"dspHle", locale);
        const BOOL hle = [internal[@"dspHle"] boolValue];
        [choices addObject:@{@"title": DOLInternalSettingsText(@"dspHleVal", locale), @"selected": @(hle),
          @"request": @{@"kind": @"audio", @"key": @"dspHle", @"value": @1}}];
        [choices addObject:@{@"title": DOLInternalSettingsText(@"dspLleVal", locale), @"selected": @(!hle),
          @"request": @{@"kind": @"audio", @"key": @"dspHle", @"value": @0}}];
      } else if (row == 1) {
        title = DOLInternalSettingsText(@"audioFillGaps", locale);
        addBoolChoices(@"audio", @"audioFillGaps", [internal[@"audioFillGaps"] boolValue], NO);
      } else if (row == 2) {
        title = DOLInternalSettingsText(@"audioVolume", locale);
        const NSInteger cur = [internal[@"audioVolume"] integerValue];
        for (NSNumber* v in @[@0, @25, @50, @75, @100]) {
          [choices addObject:@{
            @"title": [NSString stringWithFormat:@"%ld %%", (long)v.integerValue],
            @"selected": @(cur == v.integerValue),
            @"request": @{@"kind": @"audio", @"key": @"audioVolume", @"value": v},
          }];
        }
      } else {
        title = DOLInternalSettingsText(@"audioMuted", locale);
        addBoolChoices(@"audio", @"audioMuted", [internal[@"audioMuted"] boolValue], NO);
      }
    }
    if (!choices.count) return;
    DolphinSessionMenu* child = [self child:DOLMenuChoices title:title];
    child.choices = choices;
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
    const BOOL hasPhysical = self.slot == 0
        ? DOLHasPhysicalControllerInSnapshot(self.snapshot)
        : DOLSlotHasPhysicalControllerInSnapshot(self.snapshot);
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
      [choices addObject:@{@"title": @"GameCube", @"wii": @NO, @"selected": @(!self.wii)}];
      [choices addObject:@{@"title": [self text:@"wiimote"], @"wii": @YES, @"selected": @(self.wii)}];
    } else if (row == 1) {
      NSArray* slotDevices =
          [self.snapshot[@"slotDevices"] isKindOfClass:NSArray.class] ? self.snapshot[@"slotDevices"] : @[];
      NSArray* devs = [self.snapshot[@"devices"] isKindOfClass:NSArray.class] ? self.snapshot[@"devices"] : @[];
      for (NSInteger index = 0; index < 4; index++) {
        NSString* assigned = (index < (NSInteger)slotDevices.count && [slotDevices[index] isKindOfClass:NSString.class])
            ? slotDevices[index] : @"";
        [choices addObject:@{
          @"title": [NSString stringWithFormat:@"%ld", (long)index + 1],
          @"subtitle": DOLFriendlyDeviceName(assigned, devs, self.labels[@"__locale"]),
          @"selected": @(index == self.slot),
          @"slot": @(index),
        }];
      }
    } else if (row == 2) {
      NSString* currentDev =
          [self.snapshot[@"device"] isKindOfClass:NSString.class] ? self.snapshot[@"device"] : @"";
      NSArray* devs = [self.snapshot[@"devices"] isKindOfClass:NSArray.class] ? self.snapshot[@"devices"] : @[];
      NSArray* slotDevices =
          [self.snapshot[@"slotDevices"] isKindOfClass:NSArray.class] ? self.snapshot[@"slotDevices"] : @[];
      NSString* playerPrefix = DOLVisualMapperText(@"playerPrefix", self.labels[@"__locale"]);
      if (self.slot > 0) {
        const BOOL isOff = !currentDev.length ||
            ([self.snapshot[@"portActive"] isKindOfClass:NSNumber.class] && ![self.snapshot[@"portActive"] boolValue]);
        [choices addObject:@{
          @"title": DOLVisualMapperText(@"portNoneChoice", self.labels[@"__locale"]),
          @"selected": @(isOff),
          @"request": @{@"kind": @"device", @"device": @"", @"wii": @(self.wii), @"slot": @(self.slot)},
        }];
      }
      for (NSDictionary* device in devs) {
        NSString* name = device[@"name"];
        const BOOL isTouch = [name isEqual:self.wii ? @"iOS/4/Touchscreen" : @"iOS/0/Touchscreen"];
        if (![name hasPrefix:@"MFi/"] && !(self.slot == 0 && isTouch)) continue;
        NSString* friendly = DOLFriendlyDeviceName(name, devs, self.labels[@"__locale"]);
        NSString* subtitle = nil;
        for (NSUInteger s = 0; s < slotDevices.count && s < 4; ++s) {
          if ((NSInteger)s != self.slot && [slotDevices[s] isEqual:name]) {
            subtitle = [NSString stringWithFormat:@"%@%ld", playerPrefix, (long)s + 1];
            break;
          }
        }
        NSMutableDictionary* entry = [@{
          @"title": friendly,
          @"selected": @([name isEqual:currentDev]),
          @"request": @{@"kind": @"device", @"device": name, @"wii": @(self.wii), @"slot": @(self.slot)},
        } mutableCopy];
        if (subtitle.length) entry[@"subtitle"] = subtitle;
        [choices addObject:entry];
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
  } else if (self.page == DOLMenuSkins) {
    if (row < 0 || (NSUInteger)row >= self.choices.count || !self.applySkinChoice) return;
    NSDictionary* choice = self.choices[row];
    if (![choice isKindOfClass:NSDictionary.class] || [choice[@"disabled"] boolValue]) return;
    NSString* skinId = [choice[@"id"] isKindOfClass:NSString.class] ? choice[@"id"] : @"default";
    if (!self.applySkinChoice(skinId)) { [self showFailure]; return; }
    if (self.readSkinChoices) self.choices = self.readSkinChoices() ?: @[];
    [self.navigationController popViewControllerAnimated:YES];
  } else if (self.page == DOLMenuChoices) {
    if (row < 0 || row >= self.choices.count) return;
    NSDictionary* choice = self.choices[row];
    if (![choice isKindOfClass:NSDictionary.class]) { [self showFailure]; return; }
    if ([choice[@"disabled"] boolValue]) return;
    if (choice[@"wii"] || choice[@"slot"]) {
      if (choice[@"wii"]) self.returnPage.wii = [choice[@"wii"] boolValue];
      if (choice[@"slot"]) {
        const NSInteger chosenSlot = [choice[@"slot"] integerValue];
        self.returnPage.slot = chosenSlot;
        if (self.returnPage.returnPage) self.returnPage.returnPage.slot = chosenSlot;
        if (self.onSlotChanged) self.onSlotChanged(chosenSlot);
      }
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
