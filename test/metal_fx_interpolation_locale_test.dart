import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/l10n/metal_fx_interpolation_locale.dart';

void main() {
  final english = MetalFxInterpolationLocale.values['en']!;

  // Short numeric/brand labels that are legitimately identical in Latin locales.
  const identical = <String>{
    'ps1Fi60Hz',
    'ps1Fi120Hz',
    'dsFi120Hz',
    'n3dsFi120Hz',
  };

  test('covers exactly the twelve RewindBox languages', () {
    expect(
      MetalFxInterpolationLocale.values.keys.toSet(),
      AppLocale.supportedLanguages.keys.toSet(),
    );
  });

  for (final entry in MetalFxInterpolationLocale.values.entries) {
    test('${entry.key}: complete, non-empty, no untranslated English fallback', () {
      expect(entry.value.keys.toSet(), english.keys.toSet());
      for (final item in english.entries) {
        final translated = entry.value[item.key]!;
        expect(translated.trim(), isNotEmpty, reason: '${entry.key}:${item.key}');
        if (entry.key != 'en' && !identical.contains(item.key)) {
          expect(
            translated,
            isNot(item.value),
            reason: '${entry.key}:${item.key} matches English',
          );
        }
      }
    });
  }

  test('Traditional Chinese regions resolve to zh_Hant and unknown falls back to en', () {
    for (final locale in <Locale>[
      const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
      const Locale('zh', 'TW'),
      const Locale('zh', 'HK'),
      const Locale('zh', 'MO'),
      const Locale('zh_Hant'),
    ]) {
      expect(
        MetalFxInterpolationLocale.codeFor(locale),
        'zh_Hant',
        reason: locale.toString(),
      );
      expect(
        MetalFxInterpolationLocale.forLocale(locale, 'ps1MetalFxTitle'),
        MetalFxInterpolationLocale.values['zh_Hant']!['ps1MetalFxTitle'],
      );
    }
    expect(MetalFxInterpolationLocale.codeFor(const Locale('zh')), 'zh');
    expect(MetalFxInterpolationLocale.codeFor(const Locale('fr', 'CA')), 'fr');
    expect(MetalFxInterpolationLocale.codeFor(const Locale('sv')), 'en');
  });

  test('every key referenced in screens exists and no keys are unused', () {
    final screenPaths = <String>[
      'lib/screens/libretro/libretro_ps1_metal_settings_screen.dart',
      'lib/screens/libretro/libretro_ds_metal_settings_screen.dart',
      'lib/screens/libretro/libretro_3ds_system_screen.dart',
      'lib/screens/libretro/libretro_resolution_screen.dart',
      'lib/screens/armsx2/armsx2_metal_settings_screen.dart',
    ];
    final used = <String>{};
    final pattern = RegExp(
      r"(?:_mfx|MetalFxInterpolationLocale\.text\s*\([^,]+,\s*)\s*\(?\s*'([a-zA-Z0-9_]+)'",
    );
    for (final path in screenPaths) {
      final src = File(path).readAsStringSync();
      for (final match in pattern.allMatches(src)) {
        used.add(match.group(1)!);
      }
    }
    expect(used, isNotEmpty);
    expect(used, english.keys.toSet());
  });
}
