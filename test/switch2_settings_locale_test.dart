import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/switch2_settings_locale.dart';
import 'package:neostation/services/s2arm_settings.dart';

/// The Switch 2 settings strings: 12 locales with identical keys, no empty text, the `menu.*` table and the language
/// endonyms sent to the native in-game menu.
void main() {
  const codes = ['en', 'fr', 'es', 'de', 'it', 'pt', 'ru', 'id', 'ja', 'ko', 'zh', 'zh_Hant'];
  const languages = [
    'AmericanEnglish', 'BritishEnglish', 'French', 'CanadianFrench', 'German', 'Italian', 'Spanish', 'LatinAmericanSpanish',
    'Dutch', 'Portuguese', 'BrazilianPortuguese', 'Russian', 'Polish', 'Japanese', 'Korean', 'SimplifiedChinese',
    'TraditionalChinese', 'Thai',
  ];

  test('the 12 project locales carry the same keys', () {
    expect(Switch2SettingsLocale.values.keys.toSet(), codes.toSet());
    final english = Switch2SettingsLocale.values['en']!.keys.toSet();
    for (final code in codes) {
      expect(Switch2SettingsLocale.values[code]!.keys.toSet(), english, reason: code);
    }
  });

  test('no text is empty', () {
    for (final code in codes) {
      Switch2SettingsLocale.values[code]!.forEach((key, value) {
        expect(value.trim(), isNotEmpty, reason: '$code $key');
      });
      Switch2SettingsLocale.menuStrings(code).forEach((key, value) {
        expect(value.trim(), isNotEmpty, reason: '$code $key');
      });
    }
  });

  test('every menu.* key is sent for every locale', () {
    const menuKeys = [
      'menu.title', 'menu.resume', 'menu.performanceOn', 'menu.performanceOff', 'menu.settings', 'menu.resolution',
      'menu.antiAliasing', 'menu.scalingFilter', 'menu.frameRateLimit', 'menu.mode', 'menu.imageFormat', 'menu.gameLanguage',
      'menu.nextLaunch', 'menu.quit', 'menu.quitTitle', 'menu.quitMessage', 'menu.cancel', 'menu.back', 'menu.res050',
      'menu.res075', 'menu.res100', 'menu.aaNone', 'menu.aaSmaaMedium', 'menu.aaSmaaHigh', 'menu.filterBilinear',
      'menu.filterNearest', 'menu.fps60', 'menu.fps120', 'menu.fpsUnlimited', 'menu.modeHandheld',
      'menu.modeDocked', 'menu.formatWide', 'menu.format169', 'menu.languageAuto', 'menu.liveNow',
      // The in-game benchmark (b56627d0b, 20 November).
      'menu.benchmark', 'menu.benchmarkFailed', 'menu.benchmarkInstructions', 'menu.benchmarkInterrupted',
      'menu.benchmarkInvalid', 'menu.benchmarkSaved', 'menu.benchmarkScenario', 'menu.benchmarkStart',
      // Frame generation for every game (engine rb_fg.h) and its display rate, and IPA 845 universal performance levers.
      'menu.frameGeneration', 'menu.frameGenerationOff', 'menu.frameGenerationOn', 'menu.frameGenerationUnavailable',
      'menu.fgStatusActive', 'menu.fgStatusWarmup', 'menu.fgStatusWaiting', 'menu.fgStatusSuspended', 'menu.fgStatus60HzCap',
      'menu.displayRate', 'menu.displayRateAuto', 'menu.displayRate60', 'menu.displayRate120',
      'menu.shadowQuality', 'menu.shadow100', 'menu.shadow075', 'menu.shadow050',
      'menu.pipelineMode', 'menu.pipelineFluid', 'menu.pipelineStrict',
      'menu.performanceProfile', 'menu.profileBalanced', 'menu.profilePerformance', 'menu.profileThermalDrs',
      // Settings profiles by game.
      'menu.gameSettings', 'menu.gameScope', 'menu.globalScope', 'menu.gameCreate',
    ];
    for (final code in codes) {
      final strings = Switch2SettingsLocale.menuStrings(code);
      for (final key in menuKeys) {
        expect(strings.containsKey(key), isTrue, reason: '$code $key');
      }
      expect(strings.keys.where((key) => key.startsWith('menu.')).length, menuKeys.length, reason: code);
    }
  });

  test('a game settings profile is named in every locale, and the in-game menu says the same words', () {
    const keys = ['gameSettings', 'gameSettingsHint', 'gameCustomize', 'gameReset', 'gameUsesGlobal', 'gameUsesOwn', 'globalScope'];
    const shared = {
      'menu.gameSettings': 'gameSettings',
      'menu.gameScope': 'gameUsesOwn',
      'menu.globalScope': 'globalScope',
      'menu.gameCreate': 'gameCustomize',
    };
    for (final code in codes) {
      final table = Switch2SettingsLocale.values[code]!;
      for (final key in keys) {
        expect(table[key], isNotNull, reason: '$code $key');
      }
      // The game's own words differ from the global ones.
      expect(table['gameSettings'], isNot(table['title']), reason: code);
      expect(table['gameUsesOwn'], isNot(table['gameUsesGlobal']), reason: code);
      final strings = Switch2SettingsLocale.menuStrings(code);
      shared.forEach((menu, key) => expect(strings[menu], table[key], reason: '$code $menu'));
    }
  });

  test('language names are endonyms for exactly the 18 SystemLanguage names', () {
    expect(Switch2SettingsLocale.languageNames.keys.toSet(), languages.toSet());
    expect(S2ArmSettings.gameLanguages.toSet(), languages.toSet());
    for (final code in codes) {
      final strings = Switch2SettingsLocale.menuStrings(code);
      for (final name in languages) {
        expect(strings['lang.$name'], Switch2SettingsLocale.languageNames[name], reason: '$code $name');
      }
    }
  });

  test('codeFor maps Traditional Chinese regions and unknown languages', () {
    expect(Switch2SettingsLocale.codeFor(const Locale('fr', 'CA')), 'fr');
    expect(Switch2SettingsLocale.codeFor(const Locale('zh')), 'zh');
    expect(Switch2SettingsLocale.codeFor(const Locale('zh', 'TW')), 'zh_Hant');
    expect(Switch2SettingsLocale.codeFor(const Locale('sv')), 'en');
  });
}
