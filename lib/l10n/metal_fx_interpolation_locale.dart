import 'package:flutter/widgets.dart';

/// Localized user-facing labels and plain-language explanations for
/// Apple MetalFX Spatial upscaling and MetalFX / Metal Frame Interpolation
/// across RewindBox engines (PS1 Beetle Metal 4, Nintendo DS DeSmuME Metal 4,
/// and PS2 ARMSX2 Metal).
///
/// Covers all 12 RewindBox languages: `en`, `fr`, `de`, `es`, `it`, `pt`,
/// `ru`, `id`, `ja`, `ko`, `zh`, `zh_Hant`.
abstract final class MetalFxInterpolationLocale {
  static const Map<String, Map<String, String>> values =
      <String, Map<String, String>>{
    'en': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle':
          'Filters, SMAA, MetalFX Spatial & Frame Interpolation',
      'ps1MetalFxTitle': 'MetalFX Spatial Upscaling',
      'ps1MetalFxSubtitle':
          'Apple hardware spatial upscaling that enlarges and sharpens the PS1 image with crisp edges to fit the screen, without lowering internal resolution or altering lighting. MetalFX Temporal is not used because PS1 lacks camera depth and motion vectors.',
      'ps1MetalFxUnavailable':
          'MetalFX Spatial is not available on this device or build.',
      'ps1FiTitle': 'Frame Interpolation (MetalFX)',
      'ps1FiSubtitle':
          'Generates an intermediate frame via GPU optical flow between native frames for smoother motion (30→60, 50→100, or 60→120 FPS on iOS 26+ ProMotion) without changing native game speed. Off by default; pauses automatically on FMV cutscenes, scene cuts, and high heat.',
      'ps1FiUnavailable':
          'Unavailable on this device (requires iOS 26+ with MetalFX Frame Interpolation).',
      'ps1FiTargetHzLabel': 'Frame Interpolation Target Rate',
      'proMotionUnsupportedPhone': 'Incompatible iPhone',
      'ps1Fi60Hz': '60 Hz (30→60)',
      'ps1Fi120Hz': '120 Hz (ProMotion)',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle':
          'DeSmuME Metal 4 (Default Engine) — MetalFX & Frame Interpolation',
      'dsCardSubtitle':
          'Switch between Metal 4 and DeSmuME Libretro (backup), and enable MetalFX Spatial upscaling or Metal Frame Interpolation.',
      'dsSectionTitle': 'MetalFX Spatial & Frame Interpolation',
      'dsMetalFxTitle': 'MetalFX Spatial Upscaling',
      'dsMetalFxSubtitle':
          'Apple hardware spatial upscaling that enlarges and sharpens the DS image with crisp edges to fit the screen, without lowering internal 3D resolution or altering lighting.',
      'dsMetalFxUnavailable':
          'MetalFX Spatial is not available on this device or build.',
      'dsFiLabel': 'Frame Interpolation (MetalFX)',
      'dsFiOff': 'Off (Native 60 Hz)',
      'dsFiOn': 'MetalFX Frame Interpolation (iOS 26+ · 120 Hz)',
      'dsFiUnavailable': 'MetalFX Frame Interpolation (iOS 26+ — unavailable)',
      'dsFiTargetHzLabel': 'Target Refresh Rate',
      'dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'dsFi60Hz': '60 Hz (30 → 60 FPS games)',
      'dsFiFooter':
          'Generates an intermediate frame via GPU optical flow between native frames for smoother motion (30→60 or 60→120 FPS on ProMotion) without changing native game speed. Off by default; pauses automatically on scene cuts, high heat, or Low Power Mode.',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Metal mode: direct Apple GPU rendering with native MetalFX Spatial upscaling (enlarges and sharpens the PS2 image cleanly to fit the screen) and Metal shaders.',
      'ps2UpscalerTitle': 'Display Upscaler (MetalFX Spatial / FSR / SGSR)',
      'ps2UpscalerSubtitleMetal':
          'On Metal, Apple MetalFX Spatial enlarges and sharpens the rendered PS2 image with crisp edges to fit the screen cleanly, without reducing internal resolution or altering lighting.',
      'ps2UpscalerSubtitleVulkan':
          'On Vulkan (MoltenVK), AMD FSR 1 and Snapdragon SGSR enlarge and sharpen the rendered PS2 image to fit the screen.',
      'ps2UpscalerOff': 'Off (Bilinear)',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'MetalFX Spatial Upscaling',
      'n3dsMetalFxSubtitle':
          'Apple hardware spatial upscaling enabled by default; enlarges and sharpens the 3DS image with crisp edges when internal resolution is lower than the display, with zero overhead at 10×.',
      'n3dsMetalFxUnavailable':
          'MetalFX Spatial is not available on this device or build.',
      'n3dsFiLabel': 'Frame Interpolation (MetalFX)',
      'n3dsFiOff': 'Off (Native 60 Hz)',
      'n3dsFiOn': 'MetalFX Frame Interpolation (iOS 26+ · 120 Hz)',
      'n3dsFiUnavailable': 'MetalFX Frame Interpolation (iOS 26+ — unavailable)',
      'n3dsFiTargetHzLabel': 'Target Refresh Rate',
      'n3dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'n3dsFi60Hz': '60 Hz (30 → 60 FPS games)',
      'n3dsFiFooter':
          'Generates an intermediate frame via GPU optical flow between native frames for smoother motion (30→60 or 60→120 FPS on ProMotion) without changing native game speed. Off by default; pauses automatically on scene cuts, high heat, or Low Power Mode.',
    },
    'fr': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle':
          'Filtres, SMAA, MetalFX Spatial et interpolation d’images',
      'ps1MetalFxTitle': 'Mise à l’échelle MetalFX Spatial',
      'ps1MetalFxSubtitle':
          'Mise à l’échelle matérielle Apple qui agrandit et rend plus nette l’image PS1 en suivant ses contours pour remplir l’écran proprement, sans baisser la résolution interne ni modifier l’éclairage. MetalFX Temporal n’est pas utilisé car la PS1 ne produit ni profondeur caméra ni vecteurs de mouvement.',
      'ps1MetalFxUnavailable':
          'MetalFX Spatial n’est pas disponible sur cet appareil ou ce build.',
      'ps1FiTitle': 'Interpolation d’images (MetalFX)',
      'ps1FiSubtitle':
          'Génère une image intermédiaire par flux optique GPU entre deux images natives pour une fluidité accrue (30→60, 50→100 ou 60→120 i/s sur ProMotion iOS 26+) sans changer la vitesse réelle du jeu. Désactivée par défaut ; se met en pause automatiquement sur cinématiques FMV, changements de scène et chauffe élevée.',
      'ps1FiUnavailable':
          'Indisponible sur cet appareil (nécessite iOS 26+ avec MetalFX Frame Interpolation).',
      'ps1FiTargetHzLabel': 'Fréquence cible de l’interpolation',
      'proMotionUnsupportedPhone': 'iPhone non compatible',
      'ps1Fi60Hz': '60 Hz (30→60)',
      'ps1Fi120Hz': '120 Hz (ProMotion)',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle':
          'DeSmuME Metal 4 (Moteur principal) — MetalFX et interpolation',
      'dsCardSubtitle':
          'Basculer entre Metal 4 et DeSmuME Libretro (secours), activer la mise à l’échelle MetalFX Spatial et l’interpolation d’images Metal.',
      'dsSectionTitle': 'MetalFX Spatial et interpolation d’images',
      'dsMetalFxTitle': 'Mise à l’échelle MetalFX Spatial',
      'dsMetalFxSubtitle':
          'Mise à l’échelle matérielle Apple qui agrandit et rend plus nette l’image DS en préservant les contours pour s’adapter à l’écran, sans réduire la résolution interne 3D ni modifier l’éclairage.',
      'dsMetalFxUnavailable':
          'MetalFX Spatial n’est pas disponible sur cet appareil ou ce build.',
      'dsFiLabel': 'Interpolation d’images (MetalFX)',
      'dsFiOff': 'Désactivée (60 Hz natif)',
      'dsFiOn': 'Interpolation MetalFX (iOS 26+ · 120 Hz)',
      'dsFiUnavailable': 'Interpolation MetalFX (iOS 26+ — indisponible)',
      'dsFiTargetHzLabel': 'Fréquence cible',
      'dsFi120Hz': '120 Hz (ProMotion · 60 → 120 i/s)',
      'dsFi60Hz': '60 Hz (jeux 30 → 60 i/s)',
      'dsFiFooter':
          'Génère une image intermédiaire par flux optique GPU entre deux images natives pour rendre le mouvement plus fluide (30→60 ou 60→120 i/s sur ProMotion) sans changer la vitesse du jeu. Désactivée par défaut ; se met en pause automatiquement sur changements de scène, chauffe élevée ou mode économie d’énergie.',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Mode Metal : rendu direct sur le GPU Apple avec mise à l’échelle matérielle MetalFX Spatial (agrandit et affine proprement l’image PS2 à la taille de l’écran) et shaders Metal.',
      'ps2UpscalerTitle': 'Mise à l’échelle écran (MetalFX Spatial / FSR / SGSR)',
      'ps2UpscalerSubtitleMetal':
          'Sur Metal, MetalFX Spatial d’Apple agrandit et rend plus nette l’image PS2 en suivant ses contours pour remplir l’écran proprement, sans réduire la résolution interne ni modifier l’éclairage.',
      'ps2UpscalerSubtitleVulkan':
          'Sur Vulkan (MoltenVK), AMD FSR 1 et Snapdragon SGSR agrandissent et affinent l’image PS2 pour s’adapter à l’écran.',
      'ps2UpscalerOff': 'Désactivé (Bilinéaire)',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'Mise à l’échelle MetalFX Spatial',
      'n3dsMetalFxSubtitle':
          'Mise à l’échelle matérielle Apple activée par défaut ; agrandit et affine proprement l’image 3DS en préservant les contours lorsque la résolution interne est inférieure à l’écran, sans coût à 10×.',
      'n3dsMetalFxUnavailable':
          'MetalFX Spatial n’est pas disponible sur cet appareil ou ce build.',
      'n3dsFiLabel': 'Interpolation d’images (MetalFX)',
      'n3dsFiOff': 'Désactivée (60 Hz natif)',
      'n3dsFiOn': 'Interpolation MetalFX (iOS 26+ · 120 Hz)',
      'n3dsFiUnavailable': 'Interpolation MetalFX (iOS 26+ — indisponible)',
      'n3dsFiTargetHzLabel': 'Fréquence cible',
      'n3dsFi120Hz': '120 Hz (ProMotion · 60 → 120 i/s)',
      'n3dsFi60Hz': '60 Hz (jeux 30 → 60 i/s)',
      'n3dsFiFooter':
          'Génère une image intermédiaire par flux optique GPU entre deux images natives pour rendre le mouvement plus fluide (30→60 ou 60→120 i/s sur ProMotion) sans changer la vitesse du jeu. Désactivée par défaut ; se met en pause automatiquement sur changements de scène, chauffe élevée ou mode économie d’énergie.',
    },
    'de': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle': 'Filter, SMAA, MetalFX Spatial & Bildinterpolation',
      'ps1MetalFxTitle': 'MetalFX Spatial-Skalierung',
      'ps1MetalFxSubtitle':
          'Hardwaregestützte Apple-Skalierung, die das PS1-Bild mit klaren Kanten sauber auf Bildschirmgröße vergrößert und schärft, ohne die interne Auflösung zu senken oder die Beleuchtung zu verändern. MetalFX Temporal wird nicht verwendet, da die PS1 keine Kameratiefe und keine Bewegungsvektoren liefert.',
      'ps1MetalFxUnavailable':
          'MetalFX Spatial ist auf diesem Gerät oder Build nicht verfügbar.',
      'ps1FiTitle': 'Bildinterpolation (MetalFX)',
      'ps1FiSubtitle':
          'Erzeugt per GPU-Optical-Flow ein Zwischenbild zwischen nativen Bildern für flüssigere Bewegungen (30→60, 50→100 oder 60→120 FPS auf ProMotion ab iOS 26), ohne die Spielgeschwindigkeit zu verändern. Standardmäßig aus; pausiert automatisch bei FMV-Sequenzen, Szenenwechseln und hoher Wärme.',
      'ps1FiUnavailable':
          'Auf diesem Gerät nicht verfügbar (erfordert iOS 26+ mit MetalFX-Bildinterpolation).',
      'ps1FiTargetHzLabel': 'Ziel-Bildwiederholrate der Interpolation',
      'proMotionUnsupportedPhone': 'Nicht kompatibles iPhone',
      'ps1Fi60Hz': '60 Hz (30→60)',
      'ps1Fi120Hz': '120 Hz (ProMotion)',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle':
          'DeSmuME Metal 4 (Standard-Engine) — MetalFX & Bildinterpolation',
      'dsCardSubtitle':
          'Zwischen Metal 4 und DeSmuME Libretro (Fallback) wechseln sowie MetalFX Spatial-Skalierung und Metal-Bildinterpolation aktivieren.',
      'dsSectionTitle': 'MetalFX Spatial & Bildinterpolation',
      'dsMetalFxTitle': 'MetalFX Spatial-Skalierung',
      'dsMetalFxSubtitle':
          'Hardwaregestützte Apple-Skalierung, die das DS-Bild mit scharfen Kanten sauber auf Bildschirmgröße vergrößert und schärft, ohne die interne 3D-Auflösung zu senken oder die Beleuchtung zu verändern.',
      'dsMetalFxUnavailable':
          'MetalFX Spatial ist auf diesem Gerät oder Build nicht verfügbar.',
      'dsFiLabel': 'Bildinterpolation (MetalFX)',
      'dsFiOff': 'Aus (Nativ 60 Hz)',
      'dsFiOn': 'MetalFX-Bildinterpolation (iOS 26+ · 120 Hz)',
      'dsFiUnavailable': 'MetalFX-Bildinterpolation (iOS 26+ — nicht verfügbar)',
      'dsFiTargetHzLabel': 'Ziel-Bildwiederholrate',
      'dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'dsFi60Hz': '60 Hz (Spiele 30 → 60 FPS)',
      'dsFiFooter':
          'Erzeugt per GPU-Optical-Flow ein Zwischenbild zwischen nativen Bildern für flüssigere Bewegungen (30→60 oder 60→120 FPS auf ProMotion), ohne die Spielgeschwindigkeit zu verändern. Standardmäßig aus; pausiert automatisch bei Szenenwechseln, starker Erwärmung oder Stromsparmodus.',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Metal-Modus: direktes Apple-GPU-Rendering mit nativer MetalFX Spatial-Skalierung (vergrößert und schärft das PS2-Bild sauber auf Bildschirmgröße) und Metal-Shadern.',
      'ps2UpscalerTitle': 'Bildschirm-Upscaler (MetalFX Spatial / FSR / SGSR)',
      'ps2UpscalerSubtitleMetal':
          'Unter Metal vergrößert und schärft Apple MetalFX Spatial das gerenderte PS2-Bild mit klaren Kanten sauber auf Bildschirmgröße, ohne die interne Auflösung zu verringern oder die Beleuchtung zu verändern.',
      'ps2UpscalerSubtitleVulkan':
          'Unter Vulkan (MoltenVK) vergrößern und schärfen AMD FSR 1 und Snapdragon SGSR das gerenderte PS2-Bild für den Bildschirm.',
      'ps2UpscalerOff': 'Aus (Bilinear)',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'MetalFX Spatial-Skalierung',
      'n3dsMetalFxSubtitle':
          'Standardmäßig aktive Hardware-Skalierung von Apple; vergrößert und schärft das 3DS-Bild mit klaren Kanten, wenn die interne Auflösung unter der Bildschirmauflösung liegt, ohne Mehraufwand bei 10×.',
      'n3dsMetalFxUnavailable':
          'MetalFX Spatial ist auf diesem Gerät oder Build nicht verfügbar.',
      'n3dsFiLabel': 'Bildinterpolation (MetalFX)',
      'n3dsFiOff': 'Aus (Nativ 60 Hz)',
      'n3dsFiOn': 'MetalFX-Bildinterpolation (iOS 26+ · 120 Hz)',
      'n3dsFiUnavailable': 'MetalFX-Bildinterpolation (iOS 26+ — nicht verfügbar)',
      'n3dsFiTargetHzLabel': 'Ziel-Bildwiederholrate',
      'n3dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'n3dsFi60Hz': '60 Hz (Spiele 30 → 60 FPS)',
      'n3dsFiFooter':
          'Erzeugt per GPU-Optical-Flow ein Zwischenbild zwischen nativen Bildern für flüssigere Bewegungen (30→60 oder 60→120 FPS auf ProMotion), ohne die Spielgeschwindigkeit zu verändern. Standardmäßig aus; pausiert automatisch bei Szenenwechseln, starker Erwärmung oder Stromsparmodus.',
    },
    'es': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle':
          'Filtros, SMAA, MetalFX Spatial e interpolación de fotogramas',
      'ps1MetalFxTitle': 'Escalado MetalFX Spatial',
      'ps1MetalFxSubtitle':
          'Escalado espacial por hardware de Apple que amplía y define la imagen de PS1 con bordes nítidos para ajustarla a la pantalla, sin reducir la resolución interna ni alterar la iluminación. No se usa MetalFX Temporal porque PS1 no genera profundidad de cámara ni vectores de movimiento.',
      'ps1MetalFxUnavailable':
          'MetalFX Spatial no está disponible en este dispositivo o compilación.',
      'ps1FiTitle': 'Interpolación de fotogramas (MetalFX)',
      'ps1FiSubtitle':
          'Genera un fotograma intermedio mediante flujo óptico GPU entre fotogramas nativos para lograr un movimiento más fluido (30→60, 50→100 o 60→120 FPS en ProMotion con iOS 26+) sin cambiar la velocidad real del juego. Desactivada por defecto; se pausa automáticamente en cinemáticas FMV, cambios de escena y calor elevado.',
      'ps1FiUnavailable':
          'No disponible en este dispositivo (requiere iOS 26+ con interpolación de fotogramas MetalFX).',
      'ps1FiTargetHzLabel': 'Frecuencia objetivo de interpolación',
      'proMotionUnsupportedPhone': 'iPhone no compatible',
      'ps1Fi60Hz': '60 Hz (30→60)',
      'ps1Fi120Hz': '120 Hz (ProMotion)',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle':
          'DeSmuME Metal 4 (Motor principal) — MetalFX e interpolación',
      'dsCardSubtitle':
          'Alternar entre Metal 4 y DeSmuME Libretro (respaldo) y activar el escalado MetalFX Spatial o la interpolación de fotogramas Metal.',
      'dsSectionTitle': 'MetalFX Spatial e interpolación de fotogramas',
      'dsMetalFxTitle': 'Escalado MetalFX Spatial',
      'dsMetalFxSubtitle':
          'Escalado espacial por hardware de Apple que amplía y define la imagen de DS con bordes nítidos para ajustarla a la pantalla, sin reducir la resolución 3D interna ni alterar la iluminación.',
      'dsMetalFxUnavailable':
          'MetalFX Spatial no está disponible en este dispositivo o compilación.',
      'dsFiLabel': 'Interpolación de fotogramas (MetalFX)',
      'dsFiOff': 'Desactivada (60 Hz nativo)',
      'dsFiOn': 'Interpolación MetalFX (iOS 26+ · 120 Hz)',
      'dsFiUnavailable': 'Interpolación MetalFX (iOS 26+ — no disponible)',
      'dsFiTargetHzLabel': 'Frecuencia de actualización objetivo',
      'dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'dsFi60Hz': '60 Hz (juegos 30 → 60 FPS)',
      'dsFiFooter':
          'Genera un fotograma intermedio mediante flujo óptico GPU entre fotogramas nativos para lograr un movimiento más fluido (30→60 o 60→120 FPS en ProMotion) sin cambiar la velocidad del juego. Desactivada por defecto; se pausa automáticamente en cambios de escena, calor elevado o modo de bajo consumo.',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Modo Metal: renderizado directo en la GPU de Apple con escalado nativo MetalFX Spatial (amplía y define con nitidez la imagen de PS2 a la pantalla) y shaders Metal.',
      'ps2UpscalerTitle': 'Escalador de pantalla (MetalFX Spatial / FSR / SGSR)',
      'ps2UpscalerSubtitleMetal':
          'En Metal, Apple MetalFX Spatial amplía y define la imagen renderizada de PS2 con bordes nítidos para ajustarla a la pantalla, sin reducir la resolución interna ni alterar la iluminación.',
      'ps2UpscalerSubtitleVulkan':
          'En Vulkan (MoltenVK), AMD FSR 1 y Snapdragon SGSR amplían y definen la imagen de PS2 para ajustarla a la pantalla.',
      'ps2UpscalerOff': 'Desactivado (Bilineal)',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'Escalado MetalFX Spatial',
      'n3dsMetalFxSubtitle':
          'Escalado espacial por hardware de Apple activado por defecto; amplía y define la imagen de 3DS con bordes nítidos cuando la resolución interna es inferior a la pantalla, sin coste adicional a 10×.',
      'n3dsMetalFxUnavailable':
          'MetalFX Spatial no está disponible en este dispositivo o compilación.',
      'n3dsFiLabel': 'Interpolación de fotogramas (MetalFX)',
      'n3dsFiOff': 'Desactivada (60 Hz nativo)',
      'n3dsFiOn': 'Interpolación MetalFX (iOS 26+ · 120 Hz)',
      'n3dsFiUnavailable': 'Interpolación MetalFX (iOS 26+ — no disponible)',
      'n3dsFiTargetHzLabel': 'Frecuencia de actualización objetivo',
      'n3dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'n3dsFi60Hz': '60 Hz (juegos 30 → 60 FPS)',
      'n3dsFiFooter':
          'Genera un fotograma intermedio mediante flujo óptico GPU entre fotogramas nativos para lograr un movimiento más fluido (30→60 o 60→120 FPS en ProMotion) sin cambiar la velocidad del juego. Desactivada por defecto; se pausa automáticamente en cambios de escena, calor elevado o modo de bajo consumo.',
    },
    'it': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle':
          'Filtri, SMAA, MetalFX Spatial e interpolazione fotogrammi',
      'ps1MetalFxTitle': 'Upscaling MetalFX Spatial',
      'ps1MetalFxSubtitle':
          'Upscaling spaziale hardware Apple che ingrandisce e rende più nitida l’immagine PS1 con bordi precisi per adattarla allo schermo, senza abbassare la risoluzione interna né alterare l’illuminazione. MetalFX Temporal non viene usato perché la PS1 non fornisce profondità della fotocamera né vettori di movimento.',
      'ps1MetalFxUnavailable':
          'MetalFX Spatial non è disponibile su questo dispositivo o build.',
      'ps1FiTitle': 'Interpolazione fotogrammi (MetalFX)',
      'ps1FiSubtitle':
          'Genera un fotogramma intermedio tramite flusso ottico GPU tra i fotogrammi nativi per un movimento più fluido (30→60, 50→100 o 60→120 FPS su ProMotion iOS 26+) senza cambiare la velocità reale del gioco. Disattivata di default; si mette in pausa automaticamente su filmati FMV, cambi di scena e calore elevato.',
      'ps1FiUnavailable':
          'Non disponibile su questo dispositivo (richiede iOS 26+ con MetalFX Frame Interpolation).',
      'ps1FiTargetHzLabel': 'Frequenza target interpolazione',
      'proMotionUnsupportedPhone': 'iPhone non compatibile',
      'ps1Fi60Hz': '60 Hz (30→60)',
      'ps1Fi120Hz': '120 Hz (ProMotion)',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle':
          'DeSmuME Metal 4 (Motore principale) — MetalFX e interpolazione',
      'dsCardSubtitle':
          'Scegli tra Metal 4 e DeSmuME Libretro (alternativo) e attiva l’upscaling MetalFX Spatial o l’interpolazione fotogrammi Metal.',
      'dsSectionTitle': 'MetalFX Spatial e interpolazione fotogrammi',
      'dsMetalFxTitle': 'Upscaling MetalFX Spatial',
      'dsMetalFxSubtitle':
          'Upscaling spaziale hardware Apple che ingrandisce e rende più nitida l’immagine DS con bordi precisi per adattarla allo schermo, senza abbassare la risoluzione 3D interna né alterare l’illuminazione.',
      'dsMetalFxUnavailable':
          'MetalFX Spatial non è disponibile su questo dispositivo o build.',
      'dsFiLabel': 'Interpolazione fotogrammi (MetalFX)',
      'dsFiOff': 'Disattivata (60 Hz nativo)',
      'dsFiOn': 'Interpolazione MetalFX (iOS 26+ · 120 Hz)',
      'dsFiUnavailable': 'Interpolazione MetalFX (iOS 26+ — non disponibile)',
      'dsFiTargetHzLabel': 'Frequenza di aggiornamento target',
      'dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'dsFi60Hz': '60 Hz (giochi 30 → 60 FPS)',
      'dsFiFooter':
          'Genera un fotogramma intermedio tramite flusso ottico GPU tra i fotogrammi nativi per un movimento più fluido (30→60 o 60→120 FPS su ProMotion) senza cambiare la velocità del gioco. Disattivata di default; si mette in pausa automaticamente su cambi di scena, calore elevato o Risparmio energetico.',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Modalità Metal: rendering diretto su GPU Apple con upscaling nativo MetalFX Spatial (ingrandisce e rende più nitida l’immagine PS2 sullo schermo) e shader Metal.',
      'ps2UpscalerTitle': 'Upscaler schermo (MetalFX Spatial / FSR / SGSR)',
      'ps2UpscalerSubtitleMetal':
          'Su Metal, Apple MetalFX Spatial ingrandisce e rende più nitida l’immagine PS2 renderizzata con bordi precisi per adattarla allo schermo, senza ridurre la risoluzione interna né alterare l’illuminazione.',
      'ps2UpscalerSubtitleVulkan':
          'Su Vulkan (MoltenVK), AMD FSR 1 e Snapdragon SGSR ingrandiscono e rendono più nitida l’immagine PS2 sullo schermo.',
      'ps2UpscalerOff': 'Disattivato (Bilineare)',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'Upscaling MetalFX Spatial',
      'n3dsMetalFxSubtitle':
          'Upscaling spaziale hardware Apple attivo per impostazione predefinita; ingrandisce e rende più nitida l’immagine 3DS quando la risoluzione interna è inferiore allo schermo, senza costi aggiuntivi a 10×.',
      'n3dsMetalFxUnavailable':
          'MetalFX Spatial non è disponibile su questo dispositivo o build.',
      'n3dsFiLabel': 'Interpolazione fotogrammi (MetalFX)',
      'n3dsFiOff': 'Disattivata (60 Hz nativo)',
      'n3dsFiOn': 'Interpolazione MetalFX (iOS 26+ · 120 Hz)',
      'n3dsFiUnavailable': 'Interpolazione MetalFX (iOS 26+ — non disponibile)',
      'n3dsFiTargetHzLabel': 'Frequenza di aggiornamento target',
      'n3dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'n3dsFi60Hz': '60 Hz (giochi 30 → 60 FPS)',
      'n3dsFiFooter':
          'Genera un fotogramma intermedio tramite flusso ottico GPU tra i fotogrammi nativi per un movimento più fluido (30→60 o 60→120 FPS su ProMotion) senza cambiare la velocità del gioco. Disattivata di default; si mette in pausa automaticamente su cambi di scena, calore elevato o Risparmio energetico.',
    },
    'pt': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle':
          'Filtros, SMAA, MetalFX Spatial e interpolação de quadros',
      'ps1MetalFxTitle': 'Escala MetalFX Spatial',
      'ps1MetalFxSubtitle':
          'Escala espacial por hardware da Apple que amplia e deixa a imagem de PS1 mais nítida, preservando contornos para preencher o ecrã sem reduzir a resolução interna nem alterar a iluminação. O MetalFX Temporal não é usado porque a PS1 não fornece profundidade de câmara nem vetores de movimento.',
      'ps1MetalFxUnavailable':
          'MetalFX Spatial não está disponível neste dispositivo ou versão.',
      'ps1FiTitle': 'Interpolação de quadros (MetalFX)',
      'ps1FiSubtitle':
          'Gera um quadro intermédio por fluxo ótico GPU entre quadros nativos para movimentos mais fluidos (30→60, 50→100 ou 60→120 FPS no ProMotion iOS 26+) sem alterar a velocidade real do jogo. Desativada por padrão; pausa automaticamente em cenas FMV, cortes de cena e aquecimento elevado.',
      'ps1FiUnavailable':
          'Indisponível neste dispositivo (requer iOS 26+ com MetalFX Frame Interpolation).',
      'ps1FiTargetHzLabel': 'Frequência alvo da interpolação',
      'proMotionUnsupportedPhone': 'iPhone incompatível',
      'ps1Fi60Hz': '60 Hz (30→60)',
      'ps1Fi120Hz': '120 Hz (ProMotion)',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle':
          'DeSmuME Metal 4 (Motor principal) — MetalFX e interpolação',
      'dsCardSubtitle':
          'Alternar entre Metal 4 e DeSmuME Libretro (alternativo) e ativar a escala MetalFX Spatial ou a interpolação de quadros Metal.',
      'dsSectionTitle': 'MetalFX Spatial e interpolação de quadros',
      'dsMetalFxTitle': 'Escala MetalFX Spatial',
      'dsMetalFxSubtitle':
          'Escala espacial por hardware da Apple que amplia e deixa a imagem da DS mais nítida, preservando contornos para preencher o ecrã sem reduzir a resolução 3D interna nem alterar a iluminação.',
      'dsMetalFxUnavailable':
          'MetalFX Spatial não está disponível neste dispositivo ou versão.',
      'dsFiLabel': 'Interpolação de quadros (MetalFX)',
      'dsFiOff': 'Desativada (60 Hz nativo)',
      'dsFiOn': 'Interpolação MetalFX (iOS 26+ · 120 Hz)',
      'dsFiUnavailable': 'Interpolação MetalFX (iOS 26+ — indisponível)',
      'dsFiTargetHzLabel': 'Frequência de atualização alvo',
      'dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'dsFi60Hz': '60 Hz (jogos 30 → 60 FPS)',
      'dsFiFooter':
          'Gera um quadro intermédio por fluxo ótico GPU entre quadros nativos para movimentos mais fluidos (30→60 ou 60→120 FPS no ProMotion) sem alterar a velocidade do jogo. Desativada por padrão; pausa automaticamente em cortes de cena, aquecimento elevado ou modo de poupança de energia.',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Modo Metal: renderização direta na GPU Apple com escala nativa MetalFX Spatial (amplia e dá nitidez à imagem PS2 para o ecrã) e shaders Metal.',
      'ps2UpscalerTitle': 'Upscaler de ecrã (MetalFX Spatial / FSR / SGSR)',
      'ps2UpscalerSubtitleMetal':
          'No Metal, o Apple MetalFX Spatial amplia e dá nitidez à imagem PS2 renderizada com contornos precisos para preencher o ecrã, sem reduzir a resolução interna nem alterar a iluminação.',
      'ps2UpscalerSubtitleVulkan':
          'No Vulkan (MoltenVK), AMD FSR 1 e Snapdragon SGSR ampliam e dão nitidez à imagem PS2 para preencher o ecrã.',
      'ps2UpscalerOff': 'Desativado (Bilinear)',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'Escala MetalFX Spatial',
      'n3dsMetalFxSubtitle':
          'Escala espacial por hardware da Apple ativada por padrão; amplia e deixa a imagem 3DS mais nítida quando a resolução interna é inferior ao ecrã, sem custo adicional a 10×.',
      'n3dsMetalFxUnavailable':
          'MetalFX Spatial não está disponível neste dispositivo ou versão.',
      'n3dsFiLabel': 'Interpolação de quadros (MetalFX)',
      'n3dsFiOff': 'Desativada (60 Hz nativo)',
      'n3dsFiOn': 'Interpolação MetalFX (iOS 26+ · 120 Hz)',
      'n3dsFiUnavailable': 'Interpolação MetalFX (iOS 26+ — indisponível)',
      'n3dsFiTargetHzLabel': 'Frequência de atualização alvo',
      'n3dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'n3dsFi60Hz': '60 Hz (jogos 30 → 60 FPS)',
      'n3dsFiFooter':
          'Gera um quadro intermédio por fluxo ótico GPU entre quadros nativos para movimentos mais fluidos (30→60 ou 60→120 FPS no ProMotion) sem alterar a velocidade do jogo. Desativada por padrão; pausa automaticamente em cortes de cena, aquecimento elevado ou modo de poupança de energia.',
    },
    'ru': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle':
          'Фильтры, SMAA, MetalFX Spatial и интерполяция кадров',
      'ps1MetalFxTitle': 'Масштабирование MetalFX Spatial',
      'ps1MetalFxSubtitle':
          'Аппаратное пространственное масштабирование Apple увеличивает и делает изображение PS1 чётче по контурам под размер экрана, не снижая внутреннее разрешение и не меняя освещение. MetalFX Temporal не используется, так как PS1 не выдаёт глубину камеры и векторы движения.',
      'ps1MetalFxUnavailable':
          'MetalFX Spatial недоступен на этом устройстве или в этой сборке.',
      'ps1FiTitle': 'Интерполяция кадров (MetalFX)',
      'ps1FiSubtitle':
          'Создаёт промежуточный кадр с помощью оптического потока GPU между нативными кадрами для более плавного движения (30→60, 50→100 или 60→120 к/с на ProMotion с iOS 26+) без изменения реальной скорости игры. Выключена по умолчанию; автоматически приостанавливается в видеовставках FMV, при смене сцен и перегреве.',
      'ps1FiUnavailable':
          'Недоступно на этом устройстве (требуется iOS 26+ с MetalFX Frame Interpolation).',
      'ps1FiTargetHzLabel': 'Целевая частота интерполяции',
      'proMotionUnsupportedPhone': 'Несовместимый iPhone',
      'ps1Fi60Hz': '60 Гц (30→60)',
      'ps1Fi120Hz': '120 Гц (ProMotion)',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle':
          'DeSmuME Metal 4 (основной движок) — MetalFX и интерполяция',
      'dsCardSubtitle':
          'Переключение между Metal 4 и DeSmuME Libretro (резерв), а также включение масштабирования MetalFX Spatial и интерполяции кадров Metal.',
      'dsSectionTitle': 'MetalFX Spatial и интерполяция кадров',
      'dsMetalFxTitle': 'Масштабирование MetalFX Spatial',
      'dsMetalFxSubtitle':
          'Аппаратное пространственное масштабирование Apple увеличивает и делает изображение DS чётче по контурам под размер экрана, не снижая внутреннее 3D-разрешение и не меняя освещение.',
      'dsMetalFxUnavailable':
          'MetalFX Spatial недоступен на этом устройстве или в этой сборке.',
      'dsFiLabel': 'Интерполяция кадров (MetalFX)',
      'dsFiOff': 'Выключена (нативные 60 Гц)',
      'dsFiOn': 'Интерполяция MetalFX (iOS 26+ · 120 Гц)',
      'dsFiUnavailable': 'Интерполяция MetalFX (iOS 26+ — недоступна)',
      'dsFiTargetHzLabel': 'Целевая частота обновления',
      'dsFi120Hz': '120 Гц (ProMotion · 60 → 120 к/с)',
      'dsFi60Hz': '60 Гц (игры 30 → 60 к/с)',
      'dsFiFooter':
          'Создаёт промежуточный кадр с помощью оптического потока GPU между нативными кадрами для более плавного движения (30→60 или 60→120 к/с на ProMotion) без изменения скорости игры. Выключена по умолчанию; автоматически приостанавливается при смене сцен, сильном нагреве или в режиме энергосбережения.',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Режим Metal: прямой рендеринг на GPU Apple с нативным масштабированием MetalFX Spatial (аккуратно увеличивает и повышает чёткость изображения PS2 под экран) и шейдерами Metal.',
      'ps2UpscalerTitle': 'Масштабирование экрана (MetalFX Spatial / FSR / SGSR)',
      'ps2UpscalerSubtitleMetal':
          'В режиме Metal аппаратный Apple MetalFX Spatial увеличивает и делает изображение PS2 чётче по контурам под размер экрана, не снижая внутреннее разрешение и не меняя освещение.',
      'ps2UpscalerSubtitleVulkan':
          'В режиме Vulkan (MoltenVK) AMD FSR 1 и Snapdragon SGSR увеличивают и повышают чёткость изображения PS2 под размер экрана.',
      'ps2UpscalerOff': 'Выключено (билинейное)',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'Масштабирование MetalFX Spatial',
      'n3dsMetalFxSubtitle':
          'Аппаратное масштабирование Apple, включённое по умолчанию; увеличивает и повышает чёткость изображения 3DS, если внутреннее разрешение ниже экрана, без накладных расходов при 10×.',
      'n3dsMetalFxUnavailable':
          'MetalFX Spatial недоступен на этом устройстве или в этой сборке.',
      'n3dsFiLabel': 'Интерполяция кадров (MetalFX)',
      'n3dsFiOff': 'Выключена (нативные 60 Гц)',
      'n3dsFiOn': 'Интерполяция MetalFX (iOS 26+ · 120 Гц)',
      'n3dsFiUnavailable': 'Интерполяция MetalFX (iOS 26+ — недоступна)',
      'n3dsFiTargetHzLabel': 'Целевая частота обновления',
      'n3dsFi120Hz': '120 Гц (ProMotion · 60 → 120 к/с)',
      'n3dsFi60Hz': '60 Гц (игры 30 → 60 к/с)',
      'n3dsFiFooter':
          'Создаёт промежуточный кадр с помощью оптического потока GPU между нативными кадрами для более плавного движения (30→60 или 60→120 к/с на ProMotion) без изменения скорости игры. Выключена по умолчанию; автоматически приостанавливается при смене сцен, сильном нагреве или в режиме энергосбережения.',
    },
    'id': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle':
          'Filter, SMAA, MetalFX Spatial & Interpolasi Bingkai',
      'ps1MetalFxTitle': 'Peningkatan Skala MetalFX Spatial',
      'ps1MetalFxSubtitle':
          'Peningkatan skala spasial perangkat keras Apple yang memperbesar dan menajamkan gambar PS1 dengan tepi rapi agar pas di layar, tanpa menurunkan resolusi internal atau mengubah pencahayaan. MetalFX Temporal tidak digunakan karena PS1 tidak memiliki kedalaman kamera dan vektor gerak.',
      'ps1MetalFxUnavailable':
          'MetalFX Spatial tidak tersedia di perangkat atau build ini.',
      'ps1FiTitle': 'Interpolasi Bingkai (MetalFX)',
      'ps1FiSubtitle':
          'Menghasilkan bingkai perantara melalui aliran optik GPU di antara bingkai asli agar gerakan lebih mulus (30→60, 50→100, atau 60→120 FPS di ProMotion iOS 26+) tanpa mengubah kecepatan asli game. Nonaktif secara bawaan; dijeda otomatis saat cutscene FMV, pergantian adegan, dan suhu tinggi.',
      'ps1FiUnavailable':
          'Tidak tersedia di perangkat ini (memerlukan iOS 26+ dengan MetalFX Frame Interpolation).',
      'ps1FiTargetHzLabel': 'Target Frekuensi Interpolasi',
      'proMotionUnsupportedPhone': 'iPhone tidak kompatibel',
      'ps1Fi60Hz': '60 Hz (30→60)',
      'ps1Fi120Hz': '120 Hz (ProMotion)',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle':
          'DeSmuME Metal 4 (Mesin Utama) — MetalFX & Interpolasi Bingkai',
      'dsCardSubtitle':
          'Beralih antara Metal 4 dan DeSmuME Libretro (cadangan), serta aktifkan peningkatan skala MetalFX Spatial atau Interpolasi Bingkai Metal.',
      'dsSectionTitle': 'MetalFX Spatial & Interpolasi Bingkai',
      'dsMetalFxTitle': 'Peningkatan Skala MetalFX Spatial',
      'dsMetalFxSubtitle':
          'Peningkatan skala spasial perangkat keras Apple yang memperbesar dan menajamkan gambar DS dengan tepi rapi agar pas di layar, tanpa menurunkan resolusi 3D internal atau mengubah pencahayaan.',
      'dsMetalFxUnavailable':
          'MetalFX Spatial tidak tersedia di perangkat atau build ini.',
      'dsFiLabel': 'Interpolasi Bingkai (MetalFX)',
      'dsFiOff': 'Nonaktif (60 Hz asli)',
      'dsFiOn': 'Interpolasi MetalFX (iOS 26+ · 120 Hz)',
      'dsFiUnavailable': 'Interpolasi MetalFX (iOS 26+ — tidak tersedia)',
      'dsFiTargetHzLabel': 'Frekuensi target',
      'dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'dsFi60Hz': '60 Hz (game 30 → 60 FPS)',
      'dsFiFooter':
          'Menghasilkan bingkai perantara melalui aliran optik GPU di antara bingkai asli agar gerakan lebih mulus (30→60 atau 60→120 FPS di ProMotion) tanpa mengubah kecepatan game. Nonaktif secara bawaan; dijeda otomatis saat pergantian adegan, panas tinggi, atau Mode Daya Rendah.',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Mode Metal: rendering langsung di GPU Apple dengan peningkatan skala MetalFX Spatial asli (memperbesar dan menajamkan gambar PS2 dengan rapi ke layar) dan shader Metal.',
      'ps2UpscalerTitle': 'Upscaler Layar (MetalFX Spatial / FSR / SGSR)',
      'ps2UpscalerSubtitleMetal':
          'Di Metal, Apple MetalFX Spatial memperbesar dan menajamkan gambar PS2 yang dirender dengan tepi tegas agar pas di layar, tanpa mengurangi resolusi internal atau mengubah pencahayaan.',
      'ps2UpscalerSubtitleVulkan':
          'Di Vulkan (MoltenVK), AMD FSR 1 dan Snapdragon SGSR memperbesar dan menajamkan gambar PS2 agar pas di layar.',
      'ps2UpscalerOff': 'Nonaktif (Bilinear)',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'Peningkatan Skala MetalFX Spatial',
      'n3dsMetalFxSubtitle':
          'Peningkatan skala spasial perangkat keras Apple yang aktif secara bawaan; memperbesar dan menajamkan gambar 3DS saat resolusi internal lebih rendah dari layar, tanpa beban tambahan di 10×.',
      'n3dsMetalFxUnavailable':
          'MetalFX Spatial tidak tersedia di perangkat atau build ini.',
      'n3dsFiLabel': 'Interpolasi Bingkai (MetalFX)',
      'n3dsFiOff': 'Nonaktif (60 Hz asli)',
      'n3dsFiOn': 'Interpolasi MetalFX (iOS 26+ · 120 Hz)',
      'n3dsFiUnavailable': 'Interpolasi MetalFX (iOS 26+ — tidak tersedia)',
      'n3dsFiTargetHzLabel': 'Frekuensi target',
      'n3dsFi120Hz': '120 Hz (ProMotion · 60 → 120 FPS)',
      'n3dsFi60Hz': '60 Hz (game 30 → 60 FPS)',
      'n3dsFiFooter':
          'Menghasilkan bingkai perantara melalui aliran optik GPU di antara bingkai asli agar gerakan lebih mulus (30→60 atau 60→120 FPS di ProMotion) tanpa mengubah kecepatan game. Nonaktif secara bawaan; dijeda otomatis saat pergantian adegan, panas tinggi, atau Mode Daya Rendah.',
    },
    'ja': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle': 'フィルター・SMAA・MetalFX Spatial・フレーム補間',
      'ps1MetalFxTitle': 'MetalFX Spatial アップスケール',
      'ps1MetalFxSubtitle':
          'Apple のハードウェア空間アップスケーリングにより、内部解像度を下げたり照明を変えたりせず、輪郭をくっきり保ったまま PS1 映像を画面に合わせて拡大・鮮鋭化します。PS1 にはカメラ深度やモーションベクターがないため MetalFX Temporal は使用しません。',
      'ps1MetalFxUnavailable':
          'この端末またはビルドでは MetalFX Spatial を利用できません。',
      'ps1FiTitle': 'フレーム補間 (MetalFX)',
      'ps1FiSubtitle':
          'GPU オプティカルフローでネイティブフレームの間に中間フレームを生成し、ゲーム本来の速度を変えずに動きを滑らかにします（iOS 26+ ProMotion で 30→60、50→100、60→120 FPS）。既定ではオフ。FMV ムービー、シーン切替、高温時は自動で一時停止します。',
      'ps1FiUnavailable':
          'この端末では利用できません（iOS 26+ と MetalFX フレーム補間が必要です）。',
      'ps1FiTargetHzLabel': 'フレーム補間の目標リフレッシュレート',
      'proMotionUnsupportedPhone': '非対応の iPhone',
      'ps1Fi60Hz': '60 Hz (30→60)',
      'ps1Fi120Hz': '120 Hz (ProMotion)',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle': 'DeSmuME Metal 4（標準エンジン）— MetalFX・フレーム補間',
      'dsCardSubtitle':
          'Metal 4 と DeSmuME Libretro（予備）の切替、MetalFX Spatial アップスケールや Metal フレーム補間を設定します。',
      'dsSectionTitle': 'MetalFX Spatial・フレーム補間',
      'dsMetalFxTitle': 'MetalFX Spatial アップスケール',
      'dsMetalFxSubtitle':
          'Apple のハードウェア空間アップスケーリングにより、内部 3D 解像度を下げたり照明を変えたりせず、輪郭をくっきり保ったまま DS 映像を画面に合わせて拡大・鮮鋭化します。',
      'dsMetalFxUnavailable':
          'この端末またはビルドでは MetalFX Spatial を利用できません。',
      'dsFiLabel': 'フレーム補間 (MetalFX)',
      'dsFiOff': 'オフ（ネイティブ 60 Hz）',
      'dsFiOn': 'MetalFX フレーム補間（iOS 26+・120 Hz）',
      'dsFiUnavailable': 'MetalFX フレーム補間（iOS 26+・利用不可）',
      'dsFiTargetHzLabel': '目標リフレッシュレート',
      'dsFi120Hz': '120 Hz（ProMotion・60 → 120 FPS）',
      'dsFi60Hz': '60 Hz（30 → 60 FPS ゲーム向け）',
      'dsFiFooter':
          'GPU オプティカルフローでネイティブフレームの間に中間フレームを生成し、ゲーム本来の速度を変えずに動きを滑らかにします（ProMotion で 30→60 または 60→120 FPS）。既定ではオフ。シーン切替、高温、低電力モード時は自動で一時停止します。',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Metal モード：Apple GPU への直接描画に加え、ネイティブの MetalFX Spatial アップスケール（PS2 映像を画面に合わせてくっきり拡大）と Metal シェーダーを使用します。',
      'ps2UpscalerTitle': '画面アップスケーラー（MetalFX Spatial / FSR / SGSR）',
      'ps2UpscalerSubtitleMetal':
          'Metal では Apple MetalFX Spatial が、内部解像度を下げたり照明を変えたりせず、輪郭を保ったまま PS2 の描画映像を画面に合わせて鮮明に拡大します。',
      'ps2UpscalerSubtitleVulkan':
          'Vulkan（MoltenVK）では AMD FSR 1 と Snapdragon SGSR が PS2 映像を画面に合わせて鮮明に拡大します。',
      'ps2UpscalerOff': 'オフ（バイリニア）',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'MetalFX Spatial アップスケール',
      'n3dsMetalFxSubtitle':
          '既定で有効な Apple のハードウェア空間アップスケーリングです。内部解像度が画面より低い場合に 3DS 映像を輪郭くっきり拡大・鮮鋭化し、10× ではオーバーヘッドゼロになります。',
      'n3dsMetalFxUnavailable':
          'この端末またはビルドでは MetalFX Spatial を利用できません。',
      'n3dsFiLabel': 'フレーム補間 (MetalFX)',
      'n3dsFiOff': 'オフ（ネイティブ 60 Hz）',
      'n3dsFiOn': 'MetalFX フレーム補間（iOS 26+・120 Hz）',
      'n3dsFiUnavailable': 'MetalFX フレーム補間（iOS 26+・利用不可）',
      'n3dsFiTargetHzLabel': '目標リフレッシュレート',
      'n3dsFi120Hz': '120 Hz（ProMotion・60 → 120 FPS）',
      'n3dsFi60Hz': '60 Hz（30 → 60 FPS ゲーム向け）',
      'n3dsFiFooter':
          'GPU オプティカルフローでネイティブフレームの間に中間フレームを生成し、ゲーム本来の速度を変えずに動きを滑らかにします（ProMotion で 30→60 または 60→120 FPS）。既定ではオフ。シーン切替、高温、低電力モード時は自動で一時停止します。',
    },
    'ko': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle': '필터, SMAA, MetalFX Spatial 및 프레임 보간',
      'ps1MetalFxTitle': 'MetalFX Spatial 업스케일링',
      'ps1MetalFxSubtitle':
          'Apple 하드웨어 공간 업스케일링으로 내부 해상도를 낮추거나 조명을 바꾸지 않고 윤곽선을 또렷하게 유지하며 PS1 화면을 디스플레이에 맞게 확대·선명화합니다. PS1은 카메라 깊이와 모션 벡터가 없어 MetalFX Temporal은 사용하지 않습니다.',
      'ps1MetalFxUnavailable':
          '이 기기 또는 빌드에서는 MetalFX Spatial을 사용할 수 없습니다.',
      'ps1FiTitle': '프레임 보간 (MetalFX)',
      'ps1FiSubtitle':
          'GPU 광학 흐름으로 원본 프레임 사이에 중간 프레임을 생성해 게임의 실제 속도를 바꾸지 않고 움직임을 더 부드럽게 만듭니다(iOS 26+ ProMotion에서 30→60, 50→100, 60→120 FPS). 기본값은 꺼짐이며 FMV 영상, 장면 전환, 발열 시 자동 일시 중지됩니다.',
      'ps1FiUnavailable':
          '이 기기에서는 사용할 수 없습니다(iOS 26+ 및 MetalFX 프레임 보간 필요).',
      'ps1FiTargetHzLabel': '프레임 보간 목표 주사율',
      'proMotionUnsupportedPhone': '호환되지 않는 iPhone',
      'ps1Fi60Hz': '60 Hz (30→60)',
      'ps1Fi120Hz': '120 Hz (ProMotion)',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle': 'DeSmuME Metal 4(기본 엔진) — MetalFX 및 프레임 보간',
      'dsCardSubtitle':
          'Metal 4와 DeSmuME Libretro(대체 엔진) 간 전환, MetalFX Spatial 업스케일링 및 Metal 프레임 보간을 설정합니다.',
      'dsSectionTitle': 'MetalFX Spatial 및 프레임 보간',
      'dsMetalFxTitle': 'MetalFX Spatial 업스케일링',
      'dsMetalFxSubtitle':
          'Apple 하드웨어 공간 업스케일링으로 내부 3D 해상도를 낮추거나 조명을 바꾸지 않고 윤곽선을 또렷하게 유지하며 DS 화면을 디스플레이에 맞게 확대·선명화합니다.',
      'dsMetalFxUnavailable':
          '이 기기 또는 빌드에서는 MetalFX Spatial을 사용할 수 없습니다.',
      'dsFiLabel': '프레임 보간 (MetalFX)',
      'dsFiOff': '끄기(네이티브 60 Hz)',
      'dsFiOn': 'MetalFX 프레임 보간(iOS 26+ · 120 Hz)',
      'dsFiUnavailable': 'MetalFX 프레임 보간(iOS 26+ — 사용 불가)',
      'dsFiTargetHzLabel': '목표 주사율',
      'dsFi120Hz': '120 Hz(ProMotion · 60 → 120 FPS)',
      'dsFi60Hz': '60 Hz(30 → 60 FPS 게임)',
      'dsFiFooter':
          'GPU 광학 흐름으로 원본 프레임 사이에 중간 프레임을 생성해 게임 속도를 바꾸지 않고 움직임을 더 부드럽게 만듭니다(ProMotion에서 30→60 또는 60→120 FPS). 기본값은 꺼짐이며 장면 전환, 고온, 저전력 모드에서 자동 일시 중지됩니다.',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Metal 모드: Apple GPU 직접 렌더링과 기본 MetalFX Spatial 업스케일링(PS2 화면을 디스플레이에 맞게 선명하게 확대) 및 Metal 셰이더를 사용합니다.',
      'ps2UpscalerTitle': '디스플레이 업스케일러(MetalFX Spatial / FSR / SGSR)',
      'ps2UpscalerSubtitleMetal':
          'Metal에서는 Apple MetalFX Spatial이 내부 해상도를 낮추거나 조명을 바꾸지 않고 윤곽선을 또렷하게 유지하며 렌더링된 PS2 화면을 디스플레이에 맞게 선명하게 확대합니다.',
      'ps2UpscalerSubtitleVulkan':
          'Vulkan(MoltenVK)에서는 AMD FSR 1과 Snapdragon SGSR이 PS2 화면을 디스플레이에 맞게 선명하게 확대합니다.',
      'ps2UpscalerOff': '끄기(이중 선형)',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'MetalFX Spatial 업스케일링',
      'n3dsMetalFxSubtitle':
          '기본적으로 켜져 있는 Apple 하드웨어 공간 업스케일링으로, 내부 해상도가 화면보다 낮을 때 3DS 화면을 또렷하게 확대·선명화하며 10×에서는 추가 부하가 없습니다.',
      'n3dsMetalFxUnavailable':
          '이 기기 또는 빌드에서는 MetalFX Spatial을 사용할 수 없습니다.',
      'n3dsFiLabel': '프레임 보간 (MetalFX)',
      'n3dsFiOff': '끄기(네이티브 60 Hz)',
      'n3dsFiOn': 'MetalFX 프레임 보간(iOS 26+ · 120 Hz)',
      'n3dsFiUnavailable': 'MetalFX 프레임 보간(iOS 26+ — 사용 불가)',
      'n3dsFiTargetHzLabel': '목표 주사율',
      'n3dsFi120Hz': '120 Hz(ProMotion · 60 → 120 FPS)',
      'n3dsFi60Hz': '60 Hz(30 → 60 FPS 게임)',
      'n3dsFiFooter':
          'GPU 광학 흐름으로 원본 프레임 사이에 중간 프레임을 생성해 게임 속도를 바꾸지 않고 움직임을 더 부드럽게 만듭니다(ProMotion에서 30→60 또는 60→120 FPS). 기본값은 꺼짐이며 장면 전환, 고온, 저전력 모드에서 자동 일시 중지됩니다.',
    },
    'zh': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle': '滤镜、SMAA、MetalFX Spatial 与帧插值',
      'ps1MetalFxTitle': 'MetalFX Spatial 空间缩放',
      'ps1MetalFxSubtitle':
          'Apple 硬件空间缩放可在不降低内部分辨率、不改变光照的前提下，沿边缘锐化并清晰放大 PS1 画面以适配屏幕。由于 PS1 没有相机深度与运动矢量，不使用 MetalFX Temporal。',
      'ps1MetalFxUnavailable': '此设备或当前版本不支持 MetalFX Spatial。',
      'ps1FiTitle': '帧插值（MetalFX）',
      'ps1FiSubtitle':
          '通过 GPU 光流在原生帧之间生成中间帧，在不改变游戏原生速度的前提下让画面更流畅（iOS 26+ ProMotion 支持 30→60、50→100 或 60→120 FPS）。默认关闭；遇到 FMV 过场、场景切换或机身发热时自动暂停。',
      'ps1FiUnavailable': '此设备不可用（需要 iOS 26+ 及 MetalFX 帧插值支持）。',
      'ps1FiTargetHzLabel': '帧插值目标刷新率',
      'proMotionUnsupportedPhone': '不兼容的 iPhone',
      'ps1Fi60Hz': '60 Hz（30→60）',
      'ps1Fi120Hz': '120 Hz（ProMotion）',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle': 'DeSmuME Metal 4（默认引擎）— MetalFX 与帧插值',
      'dsCardSubtitle':
          '在 Metal 4 与 DeSmuME Libretro（备用）之间切换，并开启 MetalFX Spatial 缩放或 Metal 帧插值。',
      'dsSectionTitle': 'MetalFX Spatial 与帧插值',
      'dsMetalFxTitle': 'MetalFX Spatial 空间缩放',
      'dsMetalFxSubtitle':
          'Apple 硬件空间缩放可在不降低内部 3D 分辨率、不改变光照的前提下，沿边缘锐化并清晰放大 DS 画面以适配屏幕。',
      'dsMetalFxUnavailable': '此设备或当前版本不支持 MetalFX Spatial。',
      'dsFiLabel': '帧插值（MetalFX）',
      'dsFiOff': '关闭（原生 60 Hz）',
      'dsFiOn': 'MetalFX 帧插值（iOS 26+ · 120 Hz）',
      'dsFiUnavailable': 'MetalFX 帧插值（iOS 26+ — 不可用）',
      'dsFiTargetHzLabel': '目标刷新率',
      'dsFi120Hz': '120 Hz（ProMotion · 60 → 120 FPS）',
      'dsFi60Hz': '60 Hz（30 → 60 FPS 游戏）',
      'dsFiFooter':
          '通过 GPU 光流在原生帧之间生成中间帧，在不改变游戏原生速度的前提下让动态更顺滑（ProMotion 支持 30→60 或 60→120 FPS）。默认关闭；遇到场景切换、高温或低电量模式时自动暂停。',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Metal 模式：直接调用 Apple GPU 渲染，支持原生 MetalFX Spatial 空间缩放（将 PS2 画面清晰放大至屏幕尺寸）及 Metal 着色器。',
      'ps2UpscalerTitle': '屏幕缩放器（MetalFX Spatial / FSR / SGSR）',
      'ps2UpscalerSubtitleMetal':
          '在 Metal 模式下，Apple MetalFX Spatial 可在不降低内部分辨率、不改变光照的前提下，沿边缘锐化并清晰放大渲染后的 PS2 画面以适配屏幕。',
      'ps2UpscalerSubtitleVulkan':
          '在 Vulkan（MoltenVK）模式下，AMD FSR 1 与 Snapdragon SGSR 可放大并锐化 PS2 画面以适配屏幕。',
      'ps2UpscalerOff': '关闭（双线性）',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'MetalFX Spatial 空间缩放',
      'n3dsMetalFxSubtitle':
          '默认开启的 Apple 硬件空间缩放；当内部分辨率低于屏幕时清晰放大并锐化 3DS 画面，10× 下零额外开销。',
      'n3dsMetalFxUnavailable': '此设备或当前版本不支持 MetalFX Spatial。',
      'n3dsFiLabel': '帧插值（MetalFX）',
      'n3dsFiOff': '关闭（原生 60 Hz）',
      'n3dsFiOn': 'MetalFX 帧插值（iOS 26+ · 120 Hz）',
      'n3dsFiUnavailable': 'MetalFX 帧插值（iOS 26+ — 不可用）',
      'n3dsFiTargetHzLabel': '目标刷新率',
      'n3dsFi120Hz': '120 Hz（ProMotion · 60 → 120 FPS）',
      'n3dsFi60Hz': '60 Hz（30 → 60 FPS 游戏）',
      'n3dsFiFooter':
          '通过 GPU 光流在原生帧之间生成中间帧，在不改变游戏原生速度的前提下让动态更顺滑（ProMotion 支持 30→60 或 60→120 FPS）。默认关闭；遇到场景切换、高温或低电量模式时自动暂停。',
    },
    'zh_Hant': <String, String>{
      // PlayStation 1 (Beetle Metal 4)
      'ps1SectionTitle': '濾鏡、SMAA、MetalFX Spatial 與影格插補',
      'ps1MetalFxTitle': 'MetalFX Spatial 空間縮放',
      'ps1MetalFxSubtitle':
          'Apple 硬體空間縮放可在不降低內部解析度、不改變光照的前提下，沿邊緣銳化並清晰放大 PS1 畫面以符合螢幕。由於 PS1 沒有相機深度與運動向量，因此不使用 MetalFX Temporal。',
      'ps1MetalFxUnavailable': '此裝置或目前版本不支援 MetalFX Spatial。',
      'ps1FiTitle': '影格插補（MetalFX）',
      'ps1FiSubtitle':
          '透過 GPU 光流在原生影格之間生成中間影格，在不改變遊戲原生速度的前提下讓動態更流暢（iOS 26+ ProMotion 支援 30→60、50→100 或 60→120 FPS）。預設關閉；遇到 FMV 過場、場景切換或機身發熱時會自動暫停。',
      'ps1FiUnavailable': '此裝置無法使用（需要 iOS 26+ 及 MetalFX 影格插補支援）。',
      'ps1FiTargetHzLabel': '影格插補目標更新率',
      'proMotionUnsupportedPhone': '不相容的 iPhone',
      'ps1Fi60Hz': '60 Hz（30→60）',
      'ps1Fi120Hz': '120 Hz（ProMotion）',

      // Nintendo DS (DeSmuME Metal 4)
      'dsCardTitle': 'DeSmuME Metal 4（預設引擎）— MetalFX 與影格插補',
      'dsCardSubtitle':
          '在 Metal 4 與 DeSmuME Libretro（備用）之間切換，並開啟 MetalFX Spatial 縮放或 Metal 影格插補。',
      'dsSectionTitle': 'MetalFX Spatial 與影格插補',
      'dsMetalFxTitle': 'MetalFX Spatial 空間縮放',
      'dsMetalFxSubtitle':
          'Apple 硬體空間縮放可在不降低內部 3D 解析度、不改變光照的前提下，沿邊緣銳化並清晰放大 DS 畫面以符合螢幕。',
      'dsMetalFxUnavailable': '此裝置或目前版本不支援 MetalFX Spatial。',
      'dsFiLabel': '影格插補（MetalFX）',
      'dsFiOff': '關閉（原生 60 Hz）',
      'dsFiOn': 'MetalFX 影格插補（iOS 26+ · 120 Hz）',
      'dsFiUnavailable': 'MetalFX 影格插補（iOS 26+ — 無法使用）',
      'dsFiTargetHzLabel': '目標更新率',
      'dsFi120Hz': '120 Hz（ProMotion · 60 → 120 FPS）',
      'dsFi60Hz': '60 Hz（30 → 60 FPS 遊戲）',
      'dsFiFooter':
          '透過 GPU 光流在原生影格之間生成中間影格，在不改變遊戲原生速度的前提下讓動態更順暢（ProMotion 支援 30→60 或 60→120 FPS）。預設關閉；遇到場景切換、高溫或低耗電模式時會自動暫停。',

      // PlayStation 2 (ARMSX2 Metal)
      'ps2MetalModeNote':
          'Metal 模式：直接呼叫 Apple GPU 算繪，支援原生 MetalFX Spatial 空間縮放（將 PS2 畫面清晰放大至螢幕尺寸）與 Metal 著色器。',
      'ps2UpscalerTitle': '螢幕縮放器（MetalFX Spatial / FSR / SGSR）',
      'ps2UpscalerSubtitleMetal':
          '在 Metal 模式下，Apple MetalFX Spatial 可在不降低內部解析度、不改變光照的前提下，沿邊緣銳化並清晰放大算繪後的 PS2 畫面以符合螢幕。',
      'ps2UpscalerSubtitleVulkan':
          '在 Vulkan（MoltenVK）模式下，AMD FSR 1 與 Snapdragon SGSR 可放大並銳化 PS2 畫面以符合螢幕。',
      'ps2UpscalerOff': '關閉（雙線性）',

      // Nintendo 3DS (Azahar Metal)
      'n3dsMetalFxTitle': 'MetalFX Spatial 空間縮放',
      'n3dsMetalFxSubtitle':
          '預設開啟的 Apple 硬體空間縮放；當內部解析度低於螢幕時清晰放大並銳化 3DS 畫面，10× 下零額外開銷。',
      'n3dsMetalFxUnavailable': '此裝置或目前版本不支援 MetalFX Spatial。',
      'n3dsFiLabel': '影格插補（MetalFX）',
      'n3dsFiOff': '關閉（原生 60 Hz）',
      'n3dsFiOn': 'MetalFX 影格插補（iOS 26+ · 120 Hz）',
      'n3dsFiUnavailable': 'MetalFX 影格插補（iOS 26+ — 無法使用）',
      'n3dsFiTargetHzLabel': '目標更新率',
      'n3dsFi120Hz': '120 Hz（ProMotion · 60 → 120 FPS）',
      'n3dsFi60Hz': '60 Hz（30 → 60 FPS 遊戲）',
      'n3dsFiFooter':
          '透過 GPU 光流在原生影格之間生成中間影格，在不改變遊戲原生速度的前提下讓動態更順暢（ProMotion 支援 30→60 或 60→120 FPS）。預設關閉；遇到場景切換、高溫或低耗電模式時會自動暫停。',
    },
  };

  static String codeFor(Locale locale) {
    final lang = locale.languageCode.toLowerCase();
    if (lang == 'zh_hant') return 'zh_Hant';
    if (lang == 'zh') {
      final script = locale.scriptCode?.toLowerCase();
      final country = locale.countryCode?.toUpperCase();
      if (script == 'hant' ||
          country == 'TW' ||
          country == 'HK' ||
          country == 'MO') {
        return 'zh_Hant';
      }
      return 'zh';
    }
    return values.containsKey(lang) ? lang : 'en';
  }

  static String forLocale(Locale locale, String key) {
    final code = codeFor(locale);
    return values[code]?[key] ?? values['en']![key] ?? key;
  }

  static String text(BuildContext context, String key) {
    final locale = Localizations.maybeLocaleOf(context) ?? const Locale('en');
    return forLocale(locale, key);
  }
}
