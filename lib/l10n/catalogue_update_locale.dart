import 'package:flutter/widgets.dart';
import 'package:flutter_localization/flutter_localization.dart';

/// Localized labels of the bell notification announcing automatic catalogue updates.
abstract final class CatalogueUpdateLocale {
  static const Map<String, String> _titles = {
    'de': 'Kataloge aktualisiert',
    'en': 'Catalogues updated',
    'es': 'Catálogos actualizados',
    'fr': 'Catalogues mis à jour',
    'id': 'Katalog diperbarui',
    'it': 'Cataloghi aggiornati',
    'ja': 'カタログを更新しました',
    'ko': '카탈로그가 업데이트되었습니다',
    'pt': 'Catálogos atualizados',
    'ru': 'Каталоги обновлены',
    'zh': '目录已更新',
    'zh_Hant': '目錄已更新',
  };

  /// `{added}` is replaced by [_entriesAdded] when the count grew, else by nothing.
  static const Map<String, String> _enhancements = {
    'de': 'Katalog Cheats & Verbesserungen{added}.',
    'en': 'Cheats & Enhancements{added}.',
    'es': 'Catálogo de trucos y mejoras{added}.',
    'fr': 'Cheats & Enhancements{added}.',
    'id': 'Cheat & Peningkatan{added}.',
    'it': 'Trucchi e miglioramenti{added}.',
    'ja': 'チート＆拡張{added}。',
    'ko': '치트 및 향상{added}.',
    'pt': 'Cheats e melhorias{added}.',
    'ru': 'Читы и улучшения{added}.',
    'zh': '金手指与增强{added}。',
    'zh_Hant': '金手指與增強{added}。',
  };

  /// `{added}` is replaced by [_packsAdded] when the count grew, else by nothing.
  static const Map<String, String> _textures = {
    'de': 'HD-Texturen{added}.',
    'en': 'HD textures{added}.',
    'es': 'Texturas HD{added}.',
    'fr': 'Textures HD{added}.',
    'id': 'Tekstur HD{added}.',
    'it': 'Texture HD{added}.',
    'ja': 'HDテクスチャ{added}。',
    'ko': 'HD 텍스처{added}.',
    'pt': 'Texturas HD{added}.',
    'ru': 'HD-текстуры{added}.',
    'zh': '高清纹理{added}。',
    'zh_Hant': '高畫質材質{added}。',
  };

  static const Map<String, String> _cheats = {
    'de': 'Vereinheitlichte Cheats{added}.',
    'en': 'Unified cheats{added}.',
    'es': 'Trucos unificados{added}.',
    'fr': 'Cheats unifiés{added}.',
    'id': 'Cheat terpadu{added}.',
    'it': 'Trucchi unificati{added}.',
    'ja': '統合チート{added}。',
    'ko': '통합 치트{added}.',
    'pt': 'Cheats unificados{added}.',
    'ru': 'Единые читы{added}.',
    'zh': '统一金手指{added}。',
    'zh_Hant': '統一金手指{added}。',
  };

  static const Map<String, String> _skins = {
    'de': 'Skins & Overlays{added}.',
    'en': 'Skins & overlays{added}.',
    'es': 'Skins y overlays{added}.',
    'fr': 'Skins & overlays{added}.',
    'id': 'Skin & overlay{added}.',
    'it': 'Skin e overlay{added}.',
    'ja': 'スキン＆オーバーレイ{added}。',
    'ko': '스킨 및 오버레이{added}.',
    'pt': 'Skins e overlays{added}.',
    'ru': 'Скины и оверлеи{added}.',
    'zh': '皮肤与叠加层{added}。',
    'zh_Hant': '外觀與疊加層{added}。',
  };

  static const Map<String, String> _shaders = {
    'de': 'Shader{added}.',
    'en': 'Shaders{added}.',
    'es': 'Shaders{added}.',
    'fr': 'Shaders{added}.',
    'id': 'Shader{added}.',
    'it': 'Shader{added}.',
    'ja': 'シェーダー{added}。',
    'ko': '셰이더{added}.',
    'pt': 'Shaders{added}.',
    'ru': 'Шейдеры{added}.',
    'zh': '着色器{added}。',
    'zh_Hant': '著色器{added}。',
  };

  static const Map<String, String> _s2armPso = {
    'de': 'S2Arm-PSO{added}.',
    'en': 'S2Arm PSO{added}.',
    'es': 'PSO S2Arm{added}.',
    'fr': 'PSO S2Arm{added}.',
    'id': 'PSO S2Arm{added}.',
    'it': 'PSO S2Arm{added}.',
    'ja': 'S2Arm PSO{added}。',
    'ko': 'S2Arm PSO{added}.',
    'pt': 'PSO S2Arm{added}.',
    'ru': 'PSO S2Arm{added}.',
    'zh': 'S2Arm PSO{added}。',
    'zh_Hant': 'S2Arm PSO{added}。',
  };

  /// `{count}` is replaced by the number of entries added.
  static const Map<String, String> _entriesAdded = {
    'de': ' (+{count} Einträge)',
    'en': ' (+{count} entries)',
    'es': ' (+{count} entradas)',
    'fr': ' (+{count} entrées)',
    'id': ' (+{count} entri)',
    'it': ' (+{count} voci)',
    'ja': '（+{count} 件）',
    'ko': ' (+{count}개 항목)',
    'pt': ' (+{count} entradas)',
    'ru': ' (+{count} записей)',
    'zh': '（+{count} 项）',
    'zh_Hant': '（+{count} 項）',
  };

  /// `{count}` is replaced by the number of packs added.
  static const Map<String, String> _packsAdded = {
    'de': ' (+{count} Pakete)',
    'en': ' (+{count} packs)',
    'es': ' (+{count} paquetes)',
    'fr': ' (+{count} packs)',
    'id': ' (+{count} paket)',
    'it': ' (+{count} pacchetti)',
    'ja': '（+{count} パック）',
    'ko': ' (+{count}개 팩)',
    'pt': ' (+{count} pacotes)',
    'ru': ' (+{count} наборов)',
    'zh': '（+{count} 个包）',
    'zh_Hant': '（+{count} 個包）',
  };

  /// Notification title, read without a [BuildContext].
  static String title([Locale? locale]) => _lookup(_titles, locale);

  /// Notification body: one segment per catalogue automatically updated.
  static String message({
    int? enhancementsAdded,
    int? texturesAdded,
    int? cheatsAdded,
    int? skinsAdded,
    int? shadersAdded,
    int? s2armPsoAdded,
    Locale? locale,
  }) {
    final lines = <String>[
      if (enhancementsAdded != null)
        _lookup(_enhancements, locale).replaceAll('{added}', _added(_entriesAdded, enhancementsAdded, locale)),
      if (texturesAdded != null)
        _lookup(_textures, locale).replaceAll('{added}', _added(_packsAdded, texturesAdded, locale)),
      if (cheatsAdded != null)
        _lookup(_cheats, locale).replaceAll('{added}', _added(_entriesAdded, cheatsAdded, locale)),
      if (skinsAdded != null)
        _lookup(_skins, locale).replaceAll('{added}', _added(_entriesAdded, skinsAdded, locale)),
      if (shadersAdded != null)
        _lookup(_shaders, locale).replaceAll('{added}', _added(_entriesAdded, shadersAdded, locale)),
      if (s2armPsoAdded != null)
        _lookup(_s2armPso, locale).replaceAll('{added}', _added(_entriesAdded, s2armPsoAdded, locale)),
    ];
    // No space after a full-width full stop (Chinese, Japanese).
    return lines.fold('', (text, line) => text.isEmpty || text.endsWith('。') ? '$text$line' : '$text $line');
  }

  static String _added(Map<String, String> unit, int count, Locale? locale) =>
      count > 0 ? _lookup(unit, locale).replaceAll('{count}', '$count') : '';

  /// Every table, for completeness checks.
  static const List<Map<String, String>> allTables = [
    _titles,
    _enhancements,
    _textures,
    _cheats,
    _skins,
    _shaders,
    _s2armPso,
    _entriesAdded,
    _packsAdded,
  ];

  static String _lookup(Map<String, String> values, Locale? locale) {
    final current = locale ?? FlutterLocalization.instance.currentLocale;
    if (current == null) return values['en']!;
    return values[_localeKey(current)] ?? values['en']!;
  }

  static String _localeKey(Locale locale) {
    if (locale.languageCode == 'zh') {
      final scriptCode = locale.scriptCode?.toLowerCase();
      final countryCode = locale.countryCode?.toUpperCase();
      if (scriptCode == 'hant' || countryCode == 'TW' || countryCode == 'HK' || countryCode == 'MO') {
        return 'zh_Hant';
      }
    }
    return locale.languageCode;
  }
}
