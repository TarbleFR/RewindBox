// SPDX-License-Identifier: GPL-2.0-or-later
// Runtime MetalFX device/iOS capability detection and 12-locale UI strings for
// DolphiniOS graphics settings. Dynamically resolves Metal and MetalFX symbols
// so isolated UIKit test targets need no extra framework linkage.
#pragma once
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>

NS_ASSUME_NONNULL_BEGIN

static inline id _Nullable DOLMetalDefaultDevice(void) {
  static id device = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_LOCAL);
    typedef id (*CreateDeviceFn)(void);
    CreateDeviceFn createFn = (CreateDeviceFn)dlsym(RTLD_DEFAULT, "MTLCreateSystemDefaultDevice");
    if (createFn) device = createFn();
  });
  return device;
}

static inline BOOL DOLMetalFXSupportsClass(NSString* className) {
  id device = DOLMetalDefaultDevice();
  if (!device) return NO;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", RTLD_LAZY | RTLD_LOCAL);
  });
  Class cls = NSClassFromString(className);
  SEL sel = NSSelectorFromString(@"supportsDevice:");
  if (!cls || ![cls respondsToSelector:sel]) return NO;
  return ((BOOL (*)(id, SEL, id))objc_msgSend)(cls, sel, device);
}

static inline BOOL DOLMetalFXSpatialSupported(void) {
  if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 16) {
    return DOLMetalFXSupportsClass(@"MTLFXSpatialScalerDescriptor");
  }
  return NO;
}

static inline BOOL DOLMetalFXFrameGenRequiresNewerOS(void) {
  return NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26;
}

static inline BOOL DOLMetalFXFrameGenSupported(void) {
  if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26) {
    return DOLMetalFXSupportsClass(@"MTLFXFrameInterpolatorDescriptor");
  }
  return NO;
}

static inline BOOL DOLDisplaySupportsProMotion120Hz(UIView* _Nullable view) {
  UIScreen* screen = view.window.screen ?: UIScreen.mainScreen;
  return screen && screen.maximumFramesPerSecond >= 120;
}

static inline NSString* DOLMetalFXText(NSString* key, NSString* _Nullable locale) {
  static NSDictionary<NSString*, NSDictionary<NSString*, NSString*>*>* table;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    table = @{
      @"en": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"Spatial image upscaling",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"Frame interpolation for smoother motion",
        @"frameGenOn120Hz": @"On · ProMotion 120 Hz",
        @"unavailable": @"Unavailable on this device",
        @"requiresIOS26": @"Requires iOS 26 or later",
        @"help": @"MetalFX Spatial and MetalFX Frame Generation are independent and keep your chosen internal resolution unchanged. Frame Generation uses ProMotion 120 Hz when supported without altering native emulation speed.",
      },
      @"fr": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"Agrandissement spatial de l’image",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"Interpolation d’images pour plus de fluidité",
        @"frameGenOn120Hz": @"Activé · ProMotion 120 Hz",
        @"unavailable": @"Indisponible sur cet appareil",
        @"requiresIOS26": @"Nécessite iOS 26 ou ultérieur",
        @"help": @"MetalFX Spatial et MetalFX Frame Generation sont indépendants et conservent votre résolution interne sans la réduire. Frame Generation exploite ProMotion 120 Hz lorsque l’appareil le permet, sans modifier la vitesse d’émulation native.",
      },
      @"de": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"Räumliche Bildskalierung",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"Zwischenbildberechnung für flüssigere Darstellung",
        @"frameGenOn120Hz": @"Ein · ProMotion 120 Hz",
        @"unavailable": @"Auf diesem Gerät nicht verfügbar",
        @"requiresIOS26": @"Erfordert iOS 26 oder neuer",
        @"help": @"MetalFX Spatial und MetalFX Frame Generation sind unabhängig voneinander und verringern die gewählte interne Auflösung nicht. Frame Generation nutzt ProMotion 120 Hz ohne Änderung der nativen Emulationsgeschwindigkeit.",
      },
      @"es": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"Reescalado espacial de imagen",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"Interpolación de fotogramas para mayor fluidez",
        @"frameGenOn120Hz": @"Activado · ProMotion 120 Hz",
        @"unavailable": @"No disponible en este dispositivo",
        @"requiresIOS26": @"Requiere iOS 26 o posterior",
        @"help": @"MetalFX Spatial y MetalFX Frame Generation son independientes y mantienen tu resolución interna sin reducirla. Frame Generation aprovecha ProMotion 120 Hz cuando es compatible sin alterar la velocidad nativa.",
      },
      @"it": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"Upscaling spaziale dell’immagine",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"Interpolazione dei fotogrammi per maggiore fluidità",
        @"frameGenOn120Hz": @"Attivo · ProMotion 120 Hz",
        @"unavailable": @"Non disponibile su questo dispositivo",
        @"requiresIOS26": @"Richiede iOS 26 o successivo",
        @"help": @"MetalFX Spatial e MetalFX Frame Generation sono indipendenti e mantengono la risoluzione interna selezionata. Frame Generation sfrutta ProMotion 120 Hz quando supportato senza modificare la velocità nativa.",
      },
      @"pt": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"Aumento espacial da imagem",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"Interpolação de fotogramas para maior fluidez",
        @"frameGenOn120Hz": @"Ativado · ProMotion 120 Hz",
        @"unavailable": @"Indisponível neste dispositivo",
        @"requiresIOS26": @"Requer iOS 26 ou posterior",
        @"help": @"MetalFX Spatial e MetalFX Frame Generation são independentes e mantêm a resolução interna escolhida. Frame Generation utiliza ProMotion 120 Hz quando compatível sem alterar a velocidade nativa.",
      },
      @"ru": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"Пространственное масштабирование изображения",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"Интерполяция кадров для более плавного движения",
        @"frameGenOn120Hz": @"Вкл. · ProMotion 120 Гц",
        @"unavailable": @"Недоступно на этом устройстве",
        @"requiresIOS26": @"Требуется iOS 26 или новее",
        @"help": @"MetalFX Spatial и MetalFX Frame Generation независимы и не снижают выбранное внутреннее разрешение. Frame Generation использует ProMotion 120 Гц без изменения исходной скорости эмуляции.",
      },
      @"id": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"Peningkatan skala spasial gambar",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"Interpolasi frame agar tampilan lebih mulus",
        @"frameGenOn120Hz": @"Aktif · ProMotion 120 Hz",
        @"unavailable": @"Tidak tersedia di perangkat ini",
        @"requiresIOS26": @"Memerlukan iOS 26 atau lebih baru",
        @"help": @"MetalFX Spatial dan MetalFX Frame Generation bekerja secara independen tanpa menurunkan resolusi internal. Frame Generation memanfaatkan ProMotion 120 Hz bila didukung tanpa mengubah kecepatan emulasi asli.",
      },
      @"ja": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"画像の空間アップスケーリング",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"フレーム補間による滑らかな表示",
        @"frameGenOn120Hz": @"オン · ProMotion 120 Hz",
        @"unavailable": @"このデバイスでは利用できません",
        @"requiresIOS26": @"iOS 26 以降が必要です",
        @"help": @"MetalFX Spatial と MetalFX Frame Generation は独立して設定でき、選択した内部解像度を下げません。Frame Generation は対応環境で ProMotion 120 Hz を活用し、ネイティブのエミュレーション速度を変更しません。",
      },
      @"ko": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"공간 이미지 업스케일링",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"더 부드러운 화면을 위한 프레임 보간",
        @"frameGenOn120Hz": @"켬 · ProMotion 120 Hz",
        @"unavailable": @"이 기기에서는 사용할 수 없습니다",
        @"requiresIOS26": @"iOS 26 이상 필요",
        @"help": @"MetalFX Spatial과 MetalFX Frame Generation은 독립적으로 설정할 수 있으며 선택한 내부 해상도를 낮추지 않습니다. Frame Generation은 지원 기기에서 ProMotion 120 Hz를 활용하며 기본 에뮬레이션 속도를 변경하지 않습니다.",
      },
      @"zh": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"空间图像缩放增强",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"帧插值提升画面流畅度",
        @"frameGenOn120Hz": @"开启 · ProMotion 120 Hz",
        @"unavailable": @"此设备不支持",
        @"requiresIOS26": @"需要 iOS 26 或更高版本",
        @"help": @"MetalFX Spatial 与 MetalFX Frame Generation 相互独立，不会自动降低您选择的内部渲染分辨率。Frame Generation 在支持的设备上利用 ProMotion 120 Hz，不改变原生模拟速度。",
      },
      @"zh_Hant": @{
        @"section": @"MetalFX",
        @"spatialTitle": @"MetalFX Spatial",
        @"spatialDetail": @"空間影像縮放增強",
        @"frameGenTitle": @"MetalFX Frame Generation",
        @"frameGenDetail": @"影格插補提升畫面流暢度",
        @"frameGenOn120Hz": @"開啟 · ProMotion 120 Hz",
        @"unavailable": @"此裝置不支援",
        @"requiresIOS26": @"需要 iOS 26 或更新版本",
        @"help": @"MetalFX Spatial 與 MetalFX Frame Generation 彼此獨立，不會自動降低您選擇的內部解析度。Frame Generation 在支援的裝置上運用 ProMotion 120 Hz，不改變原生模擬速度。",
      },
    };
  });
  NSString* lang = locale.length ? locale : @"en";
  NSDictionary* dict = table[lang] ?: table[[lang componentsSeparatedByString:@"_"].firstObject ?: @"en"] ?: table[@"en"];
  return dict[key] ?: table[@"en"][key] ?: key;
}

NS_ASSUME_NONNULL_END
