import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/themes/interface_style.dart';

void main() {
  const defaults = InterfaceStyleSettings.defaults;

  test('defaults match the restored classic RewindBox / NeoStation HUD', () {
    expect(defaults.tabEffectIntensity, 0.5);
    expect(defaults.glassIntensity, 0.35);
    expect(defaults.transparency, 0.3);
    expect(defaults.blur, 0.0);
    expect(defaults.contrast, 0.55);
    expect(defaults.cornerRadius, 0.5);
    expect(defaults.depth, 0.3);
    expect(defaults.style, InterfaceStyle.neoStation);
    expect(defaults.tabBarStyle, TabBarStyle.classic);
    expect(defaults.tabIndicator, TabIndicatorStyle.solid);
    expect(defaults.tabLabels, TabLabelMode.hidden);
    expect(defaults.motion, MotionLevel.full);
    // Restored classic HUD: LB/RB glyphs visible, full status pill, theme
    // accent, ring focus, floating side-menu bubbles and system bubbles on.
    expect(defaults.showTabBumpers, isTrue);
    expect(defaults.showClock, isTrue);
    expect(defaults.showNotifications, isTrue);
    expect(defaults.showDeviceBattery, isTrue);
    expect(defaults.showControllerBattery, isTrue);
    expect(defaults.accent, AccentColor.theme);
    expect(defaults.focusIndicator, FocusIndicatorStyle.ring);
    expect(defaults.showSideMenuPanel, isFalse);
    expect(defaults.showSystemBubbles, isTrue);
    expect(defaults.showSystemTitles, isTrue);
  });

  test('encode and decode round-trip every field', () {
    const custom = InterfaceStyleSettings(
      style: InterfaceStyle.classic,
      tabBarStyle: TabBarStyle.compact,
      tabIndicator: TabIndicatorStyle.underline,
      tabIconSize: TabIconSize.large,
      tabLabels: TabLabelMode.always,
      tabEffectIntensity: 0.1,
      glassIntensity: 0.2,
      transparency: 0.3,
      blur: 0.4,
      tint: GlassTint.warm,
      contrast: 0.6,
      cornerRadius: 0.7,
      density: InterfaceDensity.comfortable,
      depth: 0.8,
      motion: MotionLevel.reduced,
      showTabBumpers: true,
      showClock: false,
      showNotifications: false,
      showDeviceBattery: false,
      showControllerBattery: false,
      accent: AccentColor.cyan,
      focusIndicator: FocusIndicatorStyle.ringGlow,
      showSideMenuPanel: true,
      showSystemBubbles: false,
      showSystemTitles: false,
    );
    final decoded = InterfaceStyleSettings.decode(custom.encode());
    expect(decoded, custom);
    expect(decoded.hashCode, custom.hashCode);
    expect(
      jsonDecode(custom.encode())['v'],
      InterfaceStyleSettings.schemaVersion,
    );
  });

  test(
    'a malformed or future preference keeps the defaults field by field',
    () {
      expect(InterfaceStyleSettings.decode(null), defaults);
      expect(InterfaceStyleSettings.decode(''), defaults);
      expect(InterfaceStyleSettings.decode('not json'), defaults);
      expect(InterfaceStyleSettings.decode('[1,2]'), defaults);
      final partial = InterfaceStyleSettings.fromJson({
        'v': 99,
        'style': 'holographic',
        'tabBarStyle': 'compact',
        'blur': 'high',
        'depth': 7.5,
        'contrast': double.nan,
        'extra': true,
      });
      expect(
        InterfaceStyleSettings.decode(
          jsonEncode({'v': 99, 'style': 'holographic', 'depth': 7.5}),
        ).depth,
        1.0,
      );
      expect(partial.style, InterfaceStyle.neoStation);
      expect(partial.tabBarStyle, TabBarStyle.compact);
      expect(partial.blur, 0.0);
      expect(partial.depth, 1.0, reason: 'out-of-range numbers are clamped');
      expect(partial.contrast, 0.55, reason: 'NaN keeps the default');
      // A version-1 preference (no new fields) and wrongly typed flags keep
      // the new defaults.
      final v1 = InterfaceStyleSettings.fromJson({
        'v': 1,
        'style': 'classic',
        'showClock': 'no',
        'accent': 'magenta',
        'showSideMenuPanel': 1,
        'showSystemBubbles': 'off',
        'showSystemTitles': 'off',
      });
      expect(v1.style, InterfaceStyle.classic);
      expect(v1.showClock, isTrue);
      expect(v1.accent, AccentColor.theme);
      expect(v1.showSideMenuPanel, isFalse);
      // Saved before the option existed: the bubbles and titles stay on.
      expect(v1.showSystemBubbles, isTrue);
      expect(v1.showSystemTitles, isTrue);
      // An untouched v2 Liquid Glass default migrates HUD fields to v3 while
      // keeping personal status/accent/bubble toggles intact.
      final migrated = InterfaceStyleSettings.fromJson({
        'v': 2,
        'style': 'liquidGlass',
        'tabBarStyle': 'floating',
        'tabIndicator': 'lens',
        'showTabBumpers': false,
        'showClock': false,
        'accent': 'violet',
        'showSystemBubbles': false,
        'showSystemTitles': false,
      });
      expect(migrated.style, InterfaceStyle.neoStation);
      expect(migrated.tabBarStyle, TabBarStyle.classic);
      expect(migrated.tabIndicator, TabIndicatorStyle.solid);
      expect(migrated.showTabBumpers, isTrue);
      expect(migrated.showClock, isFalse);
      expect(migrated.accent, AccentColor.violet);
      expect(migrated.showSystemBubbles, isFalse);
      expect(migrated.showSystemTitles, isFalse);

      // Retired RewindBox Glacier preferences migrate cleanly back to the
      // default NeoStation look while keeping unrelated personal toggles.
      final migratedGlacier = InterfaceStyleSettings.fromJson({
        'v': 3,
        'style': 'glacier',
        'tabBarStyle': 'floating',
        'tabIndicator': 'glacier',
        'tabLabels': 'selectedOnly',
        'blur': 0.25,
        'showClock': false,
        'accent': 'cyan',
        'showSystemBubbles': false,
        'showSystemTitles': false,
        'density': 'comfortable',
      });
      expect(migratedGlacier.style, InterfaceStyle.neoStation);
      expect(migratedGlacier.tabBarStyle, TabBarStyle.classic);
      expect(migratedGlacier.tabIndicator, TabIndicatorStyle.solid);
      expect(migratedGlacier.tabLabels, TabLabelMode.hidden);
      expect(migratedGlacier.blur, 0.0);
      expect(migratedGlacier.showTabBumpers, isTrue);
      expect(migratedGlacier.showClock, isFalse);
      expect(migratedGlacier.accent, AccentColor.cyan);
      expect(migratedGlacier.showSystemBubbles, isFalse);
      expect(migratedGlacier.showSystemTitles, isFalse);
      expect(migratedGlacier.density, InterfaceDensity.comfortable);

      // Another style that only selected the retired Glacier indicator keeps
      // its style and falls back to the solid NeoStation indicator.
      final migratedIndicatorOnly = InterfaceStyleSettings.fromJson({
        'v': 3,
        'style': 'liquidGlass',
        'tabBarStyle': 'floating',
        'tabIndicator': 'glacier',
      });
      expect(migratedIndicatorOnly.style, InterfaceStyle.liquidGlass);
      expect(migratedIndicatorOnly.tabBarStyle, TabBarStyle.floating);
      expect(migratedIndicatorOnly.tabIndicator, TabIndicatorStyle.solid);
      expect(
        InterfaceStyleSettings.selectableStyles,
        isNot(contains(InterfaceStyle.glacier)),
      );
      expect(
        InterfaceStyleSettings.selectableTabIndicators,
        isNot(contains(TabIndicatorStyle.glacier)),
      );
    },
  );

  test('normalized clamps every fraction into 0..1', () {
    final wild = const InterfaceStyleSettings(
      transparency: 4,
      blur: -2,
      depth: double.infinity,
    ).normalized();
    expect(wild.transparency, 1);
    expect(wild.blur, 0);
    expect(wild.depth, 0.5);
  });

  test('a general style sets its surfaces, bar and motion, keeps the rest', () {
    const tuned = InterfaceStyleSettings(
      tabBarStyle: TabBarStyle.compact,
      tabIndicator: TabIndicatorStyle.underline,
      tabLabels: TabLabelMode.always,
      tabIconSize: TabIconSize.large,
      tint: GlassTint.accent,
      transparency: 0.9,
      blur: 0.9,
      accent: AccentColor.violet,
      showClock: false,
      focusIndicator: FocusIndicatorStyle.glow,
      showSideMenuPanel: true,
      showSystemBubbles: false,
      showSystemTitles: false,
    );
    final minimal = InterfaceStyleSettings.presetFor(
      InterfaceStyle.minimal,
      keep: tuned,
    );
    expect(minimal.style, InterfaceStyle.minimal);
    expect(minimal.tabBarStyle, TabBarStyle.compact);
    expect(minimal.tabIndicator, TabIndicatorStyle.underline);
    expect(minimal.blur, 0);
    expect(minimal.motion, MotionLevel.reduced);
    final classic = InterfaceStyleSettings.presetFor(InterfaceStyle.classic);
    final glass = InterfaceStyleSettings.presetFor(
      InterfaceStyle.liquidGlass,
      keep: classic,
    );
    expect(classic.transparency, lessThan(glass.transparency));
    expect(classic.blur, lessThan(glass.blur));
    expect(classic.tabBarStyle, TabBarStyle.classic);
    expect(classic.tabIndicator, TabIndicatorStyle.pill);
    expect(glass.transparency, 0.5);
    expect(glass.blur, 0.5);
    expect(glass.tabBarStyle, TabBarStyle.floating);
    expect(glass.tabIndicator, TabIndicatorStyle.lens);

    // NeoStation: upstream's solid pill, LB/RB glyphs, no blur.
    final neo = InterfaceStyleSettings.presetFor(
      InterfaceStyle.neoStation,
      keep: tuned,
    );
    expect(neo.style, InterfaceStyle.neoStation);
    expect(neo.tabIndicator, TabIndicatorStyle.solid);
    expect(neo.tabBarStyle, TabBarStyle.classic);
    expect(neo.showTabBumpers, isTrue);
    expect(neo.blur, 0);
    expect(neo.motion, MotionLevel.full);
    // Personal choices survive every style change.
    for (final styled in [minimal, neo]) {
      expect(styled.tabLabels, TabLabelMode.always);
      expect(styled.tabIconSize, TabIconSize.large);
      expect(styled.tint, GlassTint.accent);
      expect(styled.accent, AccentColor.violet);
      expect(styled.showClock, isFalse);
      expect(styled.focusIndicator, FocusIndicatorStyle.glow);
      expect(styled.showSideMenuPanel, isTrue);
      expect(styled.showSystemBubbles, isFalse);
      expect(styled.showSystemTitles, isFalse);
    }
    // Leaving NeoStation drops its glyphs again.
    expect(
      InterfaceStyleSettings.presetFor(
        InterfaceStyle.liquidGlass,
        keep: neo,
      ).showTabBumpers,
      isFalse,
    );
  });
}
