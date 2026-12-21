import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/in_game_menu_shortcut_locale.dart';
import 'package:neostation/services/in_game_menu_shortcut_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('defaults to select+start with Home allowed', () async {
    final config = await InGameMenuShortcutService.load();
    expect(config.buttons, <String>['select', 'start']);
    expect(config.spec, 'select+start');
    expect(config.allowHome, isTrue);
    expect(config.isDefault, isTrue);
  });

  test('normalizes aliases, ordering, and rejects unsafe single non-home keys', () {
    expect(
      InGameMenuShortcutService.normalizeTokens(<String>['R1', 'menu', 'LB']),
      <String>['start', 'l1', 'r1'],
    );
    expect(
      InGameMenuShortcutService.normalizeTokens(<String>['home']),
      <String>['home'],
    );
    expect(InGameMenuShortcutService.normalizeTokens(<String>['a']), isNull);
    expect(
      InGameMenuShortcutService.normalizeTokens(<String>[
        'l1',
        'r1',
        'l2',
        'r2',
        'start',
      ]),
      isNull,
    );
    expect(
      InGameMenuShortcutService.parseSpec('a'),
      InGameMenuShortcutService.defaultButtons,
    );
  });

  test('persists custom combination and Home toggle in SharedPreferences', () async {
    final saved = await InGameMenuShortcutService.save(
      const InGameMenuShortcutConfig(
        buttons: <String>['r1', 'l1', 'start'],
        allowHome: false,
      ),
    );
    expect(saved.spec, 'start+l1+r1');
    expect(saved.allowHome, isFalse);

    final reloaded = await InGameMenuShortcutService.load();
    expect(reloaded, saved);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(InGameMenuShortcutService.specPrefKey), 'start+l1+r1');
    expect(prefs.getBool(InGameMenuShortcutService.allowHomePrefKey), isFalse);
  });

  test('all 12 locales cover every key of InGameMenuShortcutLocale', () {
    final enKeys = InGameMenuShortcutLocale.values['en']!.keys.toSet();
    expect(InGameMenuShortcutLocale.values.length, 12);
    for (final entry in InGameMenuShortcutLocale.values.entries) {
      expect(
        entry.value.keys.toSet(),
        enKeys,
        reason: 'Missing or extra keys in locale ${entry.key}',
      );
    }
  });
}
