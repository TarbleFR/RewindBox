import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/providers/theme_provider.dart';
import 'package:neostation/themes/app_themes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the fourteen built-in palettes remain available without Glacier', () {
    // The original NeoStation built-in palettes and their order are preserved;
    // the retired RewindBox Glacier palette is no longer exposed.
    const names = <String>[
      'dark', 'light', 'oled', 'valentine', 'dracula', 'nord', 'coffee',
      'tokyo_night', 'retro', 'abyss', 'cyberpunk', 'aqua', 'palenight', 'horizon',
    ];
    expect(ThemeProvider.availableThemes.keys, orderedEquals(names));
    expect(ThemeProvider.availableThemes.containsKey('glacier'), isFalse);
    expect(ThemeProvider.themeDisplayNames.containsKey('glacier'), isFalse);
    for (final name in names) {
      expect(ThemeProvider.availableThemes[name], isNotNull);
      expect(ThemeProvider.themeDisplayNames[name], isNotEmpty);
    }
    expect(ThemeProvider.availableThemes['dark'], same(AppThemes.darkTheme));
    expect(ThemeProvider.availableThemes['light'], same(AppThemes.lightTheme));
  });
}
