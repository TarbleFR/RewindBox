import 'dart:ui';

/// Localized strings for experimental Metal 4 Hardware Ray Tracing in
/// Azahar Metal (settings card + native iOS quick menu).
abstract final class AzaharMetalRtLocale {
  static const Map<String, Map<String, String>> values =
      <String, Map<String, String>>{
    'en': {
      'rtTitle': 'Ray Tracing (Metal 4, experimental)',
      'rtSubtitle': 'Opt-in GPU lighting (RTAO, soft shadows, reflections). Off by default.',
      'rtUnsupported': 'Unavailable on this GPU',
      'rtModeOff': 'Off',
      'rtModeShadowsAo': 'RTAO + Soft Shadows',
      'rtModeFull': 'Full (AO + Shadows + Reflections)',
      'rtModeDebug': 'Debug RT (4 views)',
    },
    'fr': {
      'rtTitle': 'Ray Tracing (Metal 4, expérimental)',
      'rtSubtitle': 'Éclairage GPU optionnel (RTAO, ombres douces, reflets). Désactivé par défaut.',
      'rtUnsupported': 'Indisponible sur ce GPU',
      'rtModeOff': 'Désactivé',
      'rtModeShadowsAo': 'RTAO + Ombres douces',
      'rtModeFull': 'Complet (AO + Ombres + Reflets)',
      'rtModeDebug': 'Debug RT (4 vues)',
    },
    'de': {
      'rtTitle': 'Ray Tracing (Metal 4, experimentell)',
      'rtSubtitle': 'Optionale GPU-Beleuchtung (RTAO, weiche Schatten, Reflexionen). Standardmäßig aus.',
      'rtUnsupported': 'Auf dieser GPU nicht verfügbar',
      'rtModeOff': 'Aus',
      'rtModeShadowsAo': 'RTAO + Weiche Schatten',
      'rtModeFull': 'Vollständig (AO + Schatten + Reflexionen)',
      'rtModeDebug': 'Debug-RT (4 Ansichten)',
    },
    'es': {
      'rtTitle': 'Ray Tracing (Metal 4, experimental)',
      'rtSubtitle': 'Iluminación GPU opcional (RTAO, sombras suaves, reflejos). Desactivado por defecto.',
      'rtUnsupported': 'No disponible en esta GPU',
      'rtModeOff': 'Desactivado',
      'rtModeShadowsAo': 'RTAO + Sombras suaves',
      'rtModeFull': 'Completo (AO + Sombras + Reflejos)',
      'rtModeDebug': 'Debug RT (4 vistas)',
    },
    'it': {
      'rtTitle': 'Ray Tracing (Metal 4, sperimentale)',
      'rtSubtitle': 'Illuminazione GPU opzionale (RTAO, ombre morbide, riflessi). Disattivato per impostazione predefinita.',
      'rtUnsupported': 'Non disponibile su questa GPU',
      'rtModeOff': 'Disattivato',
      'rtModeShadowsAo': 'RTAO + Ombre morbide',
      'rtModeFull': 'Completo (AO + Ombre + Riflessi)',
      'rtModeDebug': 'Debug RT (4 viste)',
    },
    'pt': {
      'rtTitle': 'Ray Tracing (Metal 4, experimental)',
      'rtSubtitle': 'Iluminação GPU opcional (RTAO, sombras suaves, reflexos). Desativado por padrão.',
      'rtUnsupported': 'Indisponível nesta GPU',
      'rtModeOff': 'Desativado',
      'rtModeShadowsAo': 'RTAO + Sombras suaves',
      'rtModeFull': 'Completo (AO + Sombras + Reflexos)',
      'rtModeDebug': 'Debug RT (4 vistas)',
    },
    'ru': {
      'rtTitle': 'Трассировка лучей (Metal 4, эксперимент.)',
      'rtSubtitle': 'Опциональное GPU-освещение (RTAO, мягкие тени, отражения). По умолчанию выключено.',
      'rtUnsupported': 'Недоступно на этом GPU',
      'rtModeOff': 'Выключено',
      'rtModeShadowsAo': 'RTAO + мягкие тени',
      'rtModeFull': 'Полный (AO + тени + отражения)',
      'rtModeDebug': 'Отладка RT (4 вида)',
    },
    'id': {
      'rtTitle': 'Ray Tracing (Metal 4, eksperimental)',
      'rtSubtitle': 'Pencahayaan GPU opsional (RTAO, bayangan halus, pantulan). Nonaktif secara default.',
      'rtUnsupported': 'Tidak tersedia di GPU ini',
      'rtModeOff': 'Nonaktif',
      'rtModeShadowsAo': 'RTAO + Bayangan Halus',
      'rtModeFull': 'Penuh (AO + Bayangan + Pantulan)',
      'rtModeDebug': 'Debug RT (4 tampilan)',
    },
    'ja': {
      'rtTitle': 'レイトレーシング (Metal 4・実験的)',
      'rtSubtitle': '任意のGPUライティング（RTAO・ソフトシャドウ・反射）。初期値はオフ。',
      'rtUnsupported': 'このGPUでは利用できません',
      'rtModeOff': 'オフ',
      'rtModeShadowsAo': 'RTAO + ソフトシャドウ',
      'rtModeFull': 'フル（AO + シャドウ + 反射）',
      'rtModeDebug': 'デバッグ RT（4分割）',
    },
    'ko': {
      'rtTitle': '레이 트레이싱 (Metal 4, 실험적)',
      'rtSubtitle': '선택형 GPU 조명(RTAO, 부드러운 그림자, 반사). 기본값은 꺼짐.',
      'rtUnsupported': '이 GPU에서는 사용할 수 없음',
      'rtModeOff': '끄기',
      'rtModeShadowsAo': 'RTAO + 부드러운 그림자',
      'rtModeFull': '전체(AO + 그림자 + 반사)',
      'rtModeDebug': '디버그 RT(4분할)',
    },
    'zh': {
      'rtTitle': '光线追踪（Metal 4，实验性）',
      'rtSubtitle': '可选 GPU 光照（RTAO、软阴影、反射）。默认关闭。',
      'rtUnsupported': '此 GPU 不支持',
      'rtModeOff': '关闭',
      'rtModeShadowsAo': 'RTAO + 软阴影',
      'rtModeFull': '完整（AO + 阴影 + 反射）',
      'rtModeDebug': '调试 RT（4 视图）',
    },
    'zh_Hant': {
      'rtTitle': '光線追蹤（Metal 4，實驗性）',
      'rtSubtitle': '可選 GPU 光照（RTAO、柔陰影、反射）。預設關閉。',
      'rtUnsupported': '此 GPU 不支援',
      'rtModeOff': '關閉',
      'rtModeShadowsAo': 'RTAO + 柔陰影',
      'rtModeFull': '完整（AO + 陰影 + 反射）',
      'rtModeDebug': '除錯 RT（4 視圖）',
    },
  };

  static String _keyFor(Locale locale) {
    final lang = locale.languageCode.toLowerCase();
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

  static Map<String, String> toMap(Locale locale) {
    final key = _keyFor(locale);
    return Map<String, String>.from(values[key] ?? values['en']!);
  }

  static String modeLabel(Locale locale, int mode) {
    final m = values[_keyFor(locale)] ?? values['en']!;
    switch (mode) {
      case 1:
        return m['rtModeShadowsAo']!;
      case 2:
        return m['rtModeFull']!;
      case 3:
        return m['rtModeDebug']!;
      default:
        return m['rtModeOff']!;
    }
  }
}
