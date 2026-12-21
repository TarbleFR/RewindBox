import 'package:shared_preferences/shared_preferences.dart';

/// Canonical configuration for the physical gamepad shortcut that opens the
/// native iOS in-game menu across all 10 embedded RewindBox engines.
///
/// Persisted in [SharedPreferences] under keys [specPrefKey] and
/// [allowHomePrefKey], which iOS `shared_preferences` writes into
/// `NSUserDefaults.standardUserDefaults` as
/// `flutter.in_game_menu_shortcut_v1` and
/// `flutter.in_game_menu_shortcut_allow_home_v1` — read directly and
/// lock-free by `RBMenuGamepadShortcutMatchesPad()` in `rewind_translation`.
class InGameMenuShortcutConfig {
  /// Canonical ordered button tokens (e.g. `['select', 'start']` or `['home']`).
  final List<String> buttons;

  /// When true, pressing the controller's Home / PS / Xbox button also opens
  /// the in-game menu in addition to [buttons].
  final bool allowHome;

  const InGameMenuShortcutConfig({
    required this.buttons,
    required this.allowHome,
  });

  /// Canonical `+`-joined representation written to SharedPreferences.
  String get spec => buttons.join('+');

  bool get isHomeOnly => buttons.length == 1 && buttons.first == 'home';

  bool get isDefault =>
      spec == InGameMenuShortcutService.defaultSpec && allowHome;

  InGameMenuShortcutConfig copyWith({
    List<String>? buttons,
    bool? allowHome,
  }) {
    return InGameMenuShortcutConfig(
      buttons: buttons ?? this.buttons,
      allowHome: allowHome ?? this.allowHome,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! InGameMenuShortcutConfig) return false;
    if (allowHome != other.allowHome || buttons.length != other.buttons.length) {
      return false;
    }
    for (var i = 0; i < buttons.length; i++) {
      if (buttons[i] != other.buttons[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(spec, allowHome);
}

/// A curated preset displayed in Settings › Tools › In-game menu shortcut.
class InGameMenuShortcutPreset {
  final String id;
  final List<String> buttons;
  final String titleKey;
  final String? badgeKey;

  const InGameMenuShortcutPreset({
    required this.id,
    required this.buttons,
    required this.titleKey,
    this.badgeKey,
  });

  String get spec => buttons.join('+');
}

/// Service managing persistence, validation, and canonical ordering for the
/// in-game menu gamepad shortcut.
abstract final class InGameMenuShortcutService {
  static const String specPrefKey = 'in_game_menu_shortcut_v1';
  static const String allowHomePrefKey = 'in_game_menu_shortcut_allow_home_v1';

  static const String defaultSpec = 'select+start';
  static const List<String> defaultButtons = <String>['select', 'start'];

  /// All supported button tokens in canonical display & serialization order.
  /// Must stay in sync with `RBShortcutBitForToken` in `RBMenuGamepadNavigator.m`.
  static const List<String> allButtonTokens = <String>[
    'home',
    'select',
    'start',
    'l1',
    'r1',
    'l2',
    'r2',
    'l3',
    'r3',
    'dpad_up',
    'dpad_down',
    'dpad_left',
    'dpad_right',
    'a',
    'b',
    'x',
    'y',
  ];

  /// Tokens offered in the custom 2-to-4-button combination builder.
  static const List<String> customBuilderTokens = <String>[
    'select',
    'start',
    'l1',
    'r1',
    'l2',
    'r2',
    'l3',
    'r3',
    'dpad_up',
    'dpad_down',
    'dpad_left',
    'dpad_right',
    'a',
    'b',
    'x',
    'y',
  ];

  static const List<InGameMenuShortcutPreset> presets =
      <InGameMenuShortcutPreset>[
        InGameMenuShortcutPreset(
          id: 'select_start',
          buttons: <String>['select', 'start'],
          titleKey: 'presetSelectStart',
          badgeKey: 'defaultBadge',
        ),
        InGameMenuShortcutPreset(
          id: 'l3_r3',
          buttons: <String>['l3', 'r3'],
          titleKey: 'presetL3R3',
        ),
        InGameMenuShortcutPreset(
          id: 'l1_r1_start',
          buttons: <String>['start', 'l1', 'r1'],
          titleKey: 'presetL1R1Start',
        ),
        InGameMenuShortcutPreset(
          id: 'l1_r1_select',
          buttons: <String>['select', 'l1', 'r1'],
          titleKey: 'presetL1R1Select',
        ),
        InGameMenuShortcutPreset(
          id: 'l2_r2_start',
          buttons: <String>['start', 'l2', 'r2'],
          titleKey: 'presetL2R2Start',
        ),
        InGameMenuShortcutPreset(
          id: 'l1_r1_l3_r3',
          buttons: <String>['l1', 'r1', 'l3', 'r3'],
          titleKey: 'presetL1R1L3R3',
        ),
        InGameMenuShortcutPreset(
          id: 'down_l1_r1_y',
          buttons: <String>['l1', 'r1', 'dpad_down', 'y'],
          titleKey: 'presetDownL1R1Y',
        ),
        InGameMenuShortcutPreset(
          id: 'home_only',
          buttons: <String>['home'],
          titleKey: 'presetHomeOnly',
        ),
      ];

  static const Map<String, String> _aliases = <String, String>{
    'options': 'select',
    'menu': 'start',
    'lb': 'l1',
    'rb': 'r1',
    'lt': 'l2',
    'rt': 'r2',
    'up': 'dpad_up',
    'down': 'dpad_down',
    'left': 'dpad_left',
    'right': 'dpad_right',
  };

  /// Validates and canonicalizes a raw token list or `+`-separated spec string.
  /// Returns `null` if invalid (fewer than 2 non-home tokens, > 4 tokens, or
  /// unknown tokens).
  static List<String>? normalizeTokens(Iterable<String> rawTokens) {
    final seen = <String>{};
    for (final raw in rawTokens) {
      final lower = raw.trim().toLowerCase();
      if (lower.isEmpty) continue;
      final canonical = _aliases[lower] ?? lower;
      if (!allButtonTokens.contains(canonical)) return null;
      seen.add(canonical);
    }
    if (seen.length == 1 && seen.contains('home')) {
      return const <String>['home'];
    }
    if (seen.length < 2 || seen.length > 4) {
      return null;
    }
    return <String>[
      for (final token in allButtonTokens)
        if (seen.contains(token)) token,
    ];
  }

  /// Parses a stored spec string, falling back to [defaultButtons] if invalid.
  static List<String> parseSpec(String? rawSpec) {
    if (rawSpec == null || rawSpec.trim().isEmpty) {
      return defaultButtons;
    }
    var trimmed = rawSpec.trim().toLowerCase();
    if (trimmed.startsWith('custom:')) {
      trimmed = trimmed.substring(7);
    }
    return normalizeTokens(trimmed.split('+')) ?? defaultButtons;
  }

  /// Loads the currently persisted configuration.
  static Future<InGameMenuShortcutConfig> load() async {
    final prefs = await SharedPreferences.getInstance();
    final buttons = parseSpec(prefs.getString(specPrefKey));
    final rawAllowHome = prefs.getBool(allowHomePrefKey);
    final isHomeOnly = buttons.length == 1 && buttons.first == 'home';
    return InGameMenuShortcutConfig(
      buttons: buttons,
      allowHome: isHomeOnly ? true : (rawAllowHome ?? true),
    );
  }

  /// Persists a validated configuration immediately for all native iOS engines.
  static Future<InGameMenuShortcutConfig> save(
    InGameMenuShortcutConfig config,
  ) async {
    final normalized = normalizeTokens(config.buttons) ?? defaultButtons;
    final isHomeOnly = normalized.length == 1 && normalized.first == 'home';
    final effectiveAllowHome = isHomeOnly ? true : config.allowHome;
    final clean = InGameMenuShortcutConfig(
      buttons: normalized,
      allowHome: effectiveAllowHome,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(specPrefKey, clean.spec);
    await prefs.setBool(allowHomePrefKey, clean.allowHome);
    return clean;
  }

  /// Resets the shortcut to the factory default (`Select + Start` + `Home`).
  static Future<InGameMenuShortcutConfig> reset() {
    return save(
      const InGameMenuShortcutConfig(
        buttons: defaultButtons,
        allowHome: true,
      ),
    );
  }
}
