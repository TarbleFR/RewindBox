import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../l10n/metal_fx_interpolation_locale.dart';
import '../l10n/switch2_settings_locale.dart';
import '../services/s2arm_internal_service.dart';
import '../services/ui_refresh_rate_service.dart';

typedef S2ArmSettingsLoader = Future<S2ArmSettings?> Function();
typedef S2ArmSettingsSaver = Future<S2ArmSettings?> Function(S2ArmSettings settings);
typedef S2ArmGameSettingsLoader = Future<S2ArmGameSettings?> Function(String gameId);
typedef S2ArmGameSettingsSaver = Future<S2ArmGameSettings?> Function(String gameId, S2ArmSettings settings);

/// Switch 2 engine settings (Settings > Systems > Switch 2 > Emulators and the playlist menu): resolution, anti-aliasing,
/// scaling filter, frame rate limit, frame generation, console mode, image format, performance overlay and game language.
/// The native host stores them; they apply at the next game start, after RewindBox is restarted (one game per app launch).
///
/// Two scopes. Global ([gameId] null): the settings of every game without a profile. Game ([gameId], the title id the
/// launch gives the engine): without a profile the game shows the global values, read-only, and "Customize for this game"
/// gives it a profile made from them; with a profile every change is the game's alone, a global change leaves it as it is,
/// and "Back to the global settings" removes it.
class Switch2EngineSettingsPanel extends StatefulWidget {
  const Switch2EngineSettingsPanel({
    super.key,
    this.load,
    this.save,
    this.gameId,
    this.loadGame,
    this.customizeGame,
    this.saveGame,
    this.resetGame,
  });

  /// Test seams; production uses S2ArmInternalService.
  final S2ArmSettingsLoader? load;
  final S2ArmSettingsSaver? save;

  /// The game scope: the game's title id (16 hexadecimal digits); null for the global settings.
  final String? gameId;

  /// Test seams of the game scope; production uses S2ArmInternalService.
  final S2ArmGameSettingsLoader? loadGame;
  final S2ArmGameSettingsLoader? customizeGame;
  final S2ArmGameSettingsSaver? saveGame;
  final S2ArmGameSettingsLoader? resetGame;

  @override
  State<Switch2EngineSettingsPanel> createState() => _Switch2EngineSettingsPanelState();
}

class _Switch2EngineSettingsPanelState extends State<Switch2EngineSettingsPanel> {
  S2ArmSettings? _settings;

  /// Game scope: the game has its own settings profile.
  bool _custom = false;
  bool _loaded = false;
  bool _busy = false;
  bool _supports120Hz = true;

  /// No value can be changed now: one is being stored, or the game has no profile yet (game scope; "Customize" first).
  bool get _locked => _busy || (widget.gameId != null && !_custom);

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    S2ArmSettings? settings;
    var custom = false;
    try {
      final gameId = widget.gameId;
      if (gameId == null) {
        settings = await (widget.load ?? S2ArmInternalService.loadSettings)();
      } else {
        final game = await (widget.loadGame ?? S2ArmInternalService.loadGameSettings)(gameId);
        settings = game?.settings;
        custom = game?.custom ?? false;
      }
    } catch (_) {
      settings = null;
    }
    final supports120 = await UiRefreshRateService.instance.probeSupportsProMotion120Hz();
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _custom = custom;
      _supports120Hz = supports120;
      _loaded = true;
    });
  }

  Future<void> _change(S2ArmSettings next) async {
    final current = _settings;
    if (current == null || _locked) return;
    setState(() {
      _settings = next;
      _busy = true;
    });
    S2ArmSettings? stored;
    var custom = _custom;
    try {
      final gameId = widget.gameId;
      if (gameId == null) {
        stored = await (widget.save ?? S2ArmInternalService.saveSettings)(next);
      } else {
        final game = await (widget.saveGame ?? S2ArmInternalService.saveGameSettings)(gameId, next);
        stored = game?.settings;
        custom = game?.custom ?? custom;
      }
    } catch (_) {
      stored = null;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _settings = stored ?? current;
      _custom = custom;
    });
  }

  /// Game scope: "Customize for this game" ([custom] true: a profile made from the global values of the moment) or "Back to
  /// the global settings" (false: the profile is removed). The panel then shows what the native side answered.
  Future<void> _scope(bool custom) async {
    final gameId = widget.gameId;
    if (gameId == null || _busy) return;
    setState(() => _busy = true);
    S2ArmGameSettings? answer;
    try {
      final call = custom
          ? (widget.customizeGame ?? S2ArmInternalService.customizeGameSettings)
          : (widget.resetGame ?? S2ArmInternalService.resetGameSettings);
      answer = await call(gameId);
    } catch (_) {
      answer = null;
    }
    if (!mounted) return;
    final game = answer;
    setState(() {
      _busy = false;
      if (game != null) {
        _settings = game.settings;
        _custom = game.custom;
      }
    });
  }

  String _t(String key) => Switch2SettingsLocale.text(context, key);

  static const Map<String, String> _resolutionKeys = <String, String>{'0.5': 'res050', '0.75': 'res075', '1': 'res100'};
  static const Map<String, String> _shadowKeys = <String, String>{'1': 'shadow100', '0.75': 'shadow075', '0.5': 'shadow050'};
  static const Map<String, String> _aaKeys = <String, String>{
    'None': 'aaNone',
    'SmaaMedium': 'aaSmaaMedium',
    'SmaaHigh': 'aaSmaaHigh',
  };
  static const Map<String, String> _filterKeys = <String, String>{'Bilinear': 'filterBilinear', 'Nearest': 'filterNearest'};
  static const Map<String, String> _fpsKeys = <String, String>{
    '60': 'fps60',
    '120': 'fps120',
    '0': 'fpsUnlimited',
  };
  static const Map<String, String> _displayRateKeys = <String, String>{
    'auto': 'displayRateAuto',
    '60': 'displayRate60',
    '120': 'displayRate120',
  };
  static const Map<String, String> _pipelineKeys = <String, String>{'fluid': 'pipelineFluid', 'strict': 'pipelineStrict'};
  static const Map<String, String> _profileKeys = <String, String>{
    'balanced': 'profileBalanced',
    'performance': 'profilePerformance',
    'thermalDrs': 'profileThermalDrs',
  };

  Widget _dropdown({
    required Key key,
    required String title,
    required String value,
    required Map<String, String> labels,
    required ValueChanged<String> onChanged,
    Set<String> disabledValues = const <String>{},
  }) {
    final disabledColor = Theme.of(context).disabledColor;
    return ListTile(
      title: Text(title),
      trailing: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 190.r),
        child: DropdownButton<String>(
          key: key,
          value: labels.containsKey(value) ? value : null,
          isDense: true,
          isExpanded: true,
          items: [
            for (final entry in labels.entries)
              DropdownMenuItem<String>(
                value: entry.key,
                enabled: !disabledValues.contains(entry.key),
                child: Text(
                  entry.value,
                  overflow: TextOverflow.ellipsis,
                  style: disabledValues.contains(entry.key)
                      ? TextStyle(color: disabledColor)
                      : null,
                ),
              ),
          ],
          onChanged: _locked
              ? null
              : (selected) {
                  if (selected != null &&
                      selected != value &&
                      !disabledValues.contains(selected)) {
                    onChanged(selected);
                  }
                },
        ),
      ),
    );
  }

  /// Game scope: whether the game has a profile, and the button that gives it one or removes it.
  Widget _gameScope(ThemeData theme) {
    return Padding(
      padding: EdgeInsets.fromLTRB(16.r, 12.r, 16.r, 4.r),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _t(_custom ? 'gameUsesOwn' : 'gameUsesGlobal'),
            key: const ValueKey('s2arm-game-scope'),
            style: theme.textTheme.bodyMedium,
          ),
          SizedBox(height: 8.r),
          if (_custom)
            OutlinedButton.icon(
              key: const ValueKey('s2arm-game-reset'),
              onPressed: _busy ? null : () => _scope(false),
              icon: const Icon(Icons.public),
              label: Text(_t('gameReset')),
            )
          else
            FilledButton.icon(
              key: const ValueKey('s2arm-game-customize'),
              onPressed: _busy ? null : () => _scope(true),
              icon: const Icon(Icons.tune),
              label: Text(_t('gameCustomize')),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) return const SizedBox.shrink();
    final settings = _settings;
    final theme = Theme.of(context);
    if (settings == null) {
      return Padding(
        padding: EdgeInsets.all(16.r),
        child: Text(_t('unavailable'), style: theme.textTheme.bodyMedium),
      );
    }
    final languages = <String, String>{
      'auto': _t('languageAuto'),
      for (final name in S2ArmSettings.gameLanguages) name: Switch2SettingsLocale.languageNames[name] ?? name,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.gameId != null) _gameScope(theme),
        Padding(
          padding: EdgeInsets.fromLTRB(16.r, 8.r, 16.r, 4.r),
          child: Text(_t('graphicsSection'), style: theme.textTheme.titleSmall?.copyWith(color: theme.colorScheme.primary)),
        ),
        _dropdown(
          key: const ValueKey('s2arm-setting-resolution'),
          title: _t('resolution'),
          value: settings.resolutionScale,
          labels: {for (final entry in _resolutionKeys.entries) entry.key: _t(entry.value)},
          onChanged: (value) => _change(settings.copyWith(resolutionScale: value)),
        ),
        _dropdown(
          key: const ValueKey('s2arm-setting-shadow-quality'),
          title: _t('shadowQuality'),
          value: settings.shadowQuality,
          labels: {for (final entry in _shadowKeys.entries) entry.key: _t(entry.value)},
          onChanged: (value) => _change(settings.copyWith(shadowQuality: value)),
        ),
        _dropdown(
          key: const ValueKey('s2arm-setting-anti-aliasing'),
          title: _t('antiAliasing'),
          value: settings.antiAliasing,
          labels: {for (final entry in _aaKeys.entries) entry.key: _t(entry.value)},
          onChanged: (value) => _change(settings.copyWith(antiAliasing: value)),
        ),
        _dropdown(
          key: const ValueKey('s2arm-setting-scaling-filter'),
          title: _t('scalingFilter'),
          value: settings.scalingFilter,
          labels: {for (final entry in _filterKeys.entries) entry.key: _t(entry.value)},
          onChanged: (value) => _change(settings.copyWith(scalingFilter: value)),
        ),
        _dropdown(
          key: const ValueKey('s2arm-setting-frame-rate'),
          title: _t('frameRateLimit'),
          value: settings.frameRateLimit,
          labels: {for (final entry in _fpsKeys.entries) entry.key: _t(entry.value)},
          onChanged: (value) => _change(settings.copyWith(frameRateLimit: value)),
        ),
        // Frame generation for every game (engine rb_fg.h), on by default; the legacy frameInterpolation / frameInterpolationAll switches are gone.
        SwitchListTile.adaptive(
          key: const ValueKey('s2arm-setting-frame-generation'),
          value: settings.frameGeneration,
          title: Text(_t('frameGeneration')),
          subtitle: Text(_t('frameGenerationNote')),
          onChanged: _locked ? null : (value) => _change(settings.copyWith(frameGeneration: value)),
        ),
        _dropdown(
          key: const ValueKey('s2arm-setting-display-rate'),
          title: _t('displayRate'),
          value: (!_supports120Hz && settings.displayRate == '120') ? '60' : settings.displayRate,
          labels: {
            for (final entry in _displayRateKeys.entries)
              entry.key: (entry.key == '120' && !_supports120Hz)
                  ? '${_t(entry.value)} — ${MetalFxInterpolationLocale.text(context, 'proMotionUnsupportedPhone')}'
                  : _t(entry.value),
          },
          disabledValues: _supports120Hz ? const <String>{} : const <String>{'120'},
          onChanged: (value) => _change(settings.copyWith(displayRate: value)),
        ),
        _dropdown(
          key: const ValueKey('s2arm-setting-pipeline-mode'),
          title: _t('pipelineMode'),
          value: settings.pipelineMode,
          labels: {for (final entry in _pipelineKeys.entries) entry.key: _t(entry.value)},
          onChanged: (value) => _change(settings.copyWith(pipelineMode: value)),
        ),
        _dropdown(
          key: const ValueKey('s2arm-setting-performance-profile'),
          title: _t('performanceProfile'),
          value: settings.performanceProfile,
          labels: {for (final entry in _profileKeys.entries) entry.key: _t(entry.value)},
          onChanged: (value) => _change(settings.copyWith(performanceProfile: value)),
        ),
        _dropdown(
          key: const ValueKey('s2arm-setting-mode'),
          title: _t('mode'),
          value: settings.docked ? 'docked' : 'handheld',
          labels: {'handheld': _t('modeHandheld'), 'docked': _t('modeDocked')},
          onChanged: (value) => _change(settings.copyWith(docked: value == 'docked')),
        ),
        _dropdown(
          key: const ValueKey('s2arm-setting-image-format'),
          title: _t('imageFormat'),
          value: settings.widescreen ? 'wide' : '16:9',
          labels: {'wide': _t('formatWide'), '16:9': _t('format169')},
          onChanged: (value) => _change(settings.copyWith(widescreen: value == 'wide')),
        ),
        SwitchListTile.adaptive(
          key: const ValueKey('s2arm-setting-performance-overlay'),
          value: settings.performanceOverlay,
          title: Text(_t('performanceOverlay')),
          onChanged: _locked ? null : (value) => _change(settings.copyWith(performanceOverlay: value)),
        ),
        _dropdown(
          key: const ValueKey('s2arm-setting-game-language'),
          title: _t('gameLanguage'),
          value: settings.gameLanguage,
          labels: languages,
          onChanged: (value) => _change(settings.copyWith(gameLanguage: value)),
        ),
        if (widget.gameId == null)
          Padding(
            padding: EdgeInsets.fromLTRB(16.r, 8.r, 16.r, 4.r),
            child: Text(_t('globalScope'), key: const ValueKey('s2arm-global-scope'), style: theme.textTheme.bodySmall),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(16.r, 8.r, 16.r, 4.r),
          child: Text(_t('nextLaunchNote'), style: theme.textTheme.bodySmall),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(16.r, 4.r, 16.r, 12.r),
          child: Text(_t('inGameMenuNote'), style: theme.textTheme.bodySmall),
        ),
      ],
    );
  }
}
