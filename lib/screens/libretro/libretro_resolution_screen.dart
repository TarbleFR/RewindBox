import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/libretro_locale.dart';
import '../../l10n/metal_fx_interpolation_locale.dart';
import '../../services/libretro_core_catalog.dart';
import '../../services/libretro_core_option_store.dart';
import '../../services/libretro_resolution.dart';
import '../../services/libretro_resolution_service.dart';
import '../../services/libretro_video_settings_service.dart';
import '../../services/logger_service.dart';
import 'libretro_ds_metal_settings_screen.dart';
import 'libretro_n64_metal_settings_screen.dart';
import 'libretro_skin_manager_screen.dart';
import 'libretro_video_metal_settings_screen.dart';

/// "Resolution and picture" of a console (System Settings › Emulators and
/// the Consoles tab, Build 455): the internal resolution each core of the
/// console uses for every game, saved where the in-game menu saves it. A
/// core without internal resolution is explained, not hidden. Picture
/// enlargement and filtering stay in the in-game menu, which also sets a
/// resolution for one game only.
class LibretroResolutionScreen extends StatefulWidget {
  const LibretroResolutionScreen({
    super.key,
    required this.console,
    this.service,
    this.videoService,
  });

  /// Key of [LibretroCoreCatalog.consoles].
  final String console;

  /// Service to use (tests); the app's own by default.
  final LibretroResolutionService? service;

  /// Video presentation service used for GBA (mGBA) Metal 4 / MetalFX target scale.
  final LibretroVideoSettingsService? videoService;

  @override
  State<LibretroResolutionScreen> createState() => _LibretroResolutionScreenState();
}

class _LibretroResolutionScreenState extends State<LibretroResolutionScreen>
    with LibretroPageNavigation<LibretroResolutionScreen> {
  static final _log = LoggerService.instance;

  late final LibretroResolutionService _service = widget.service ?? LibretroResolutionService();
  late final LibretroVideoSettingsService _videoService = widget.videoService ?? LibretroVideoSettingsService();
  List<LibretroCoreResolution>? _cores;
  LibretroVideoSettingsSnapshot? _gbaVideo;
  Object? _error;
  String? _saving;

  String _t(String key) => LibretroLocale.text(context, key);
  String _f(String key, Map<String, Object?> values) => LibretroLocale.formatContext(context, key, values);

  String get _consoleName => LibretroCoreCatalog.consoles[widget.console]?.name ?? widget.console;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final cores = await _service.forConsole(widget.console);
      LibretroVideoSettingsSnapshot? gbaVideo;
      if (widget.console == 'gba') {
        try {
          gbaVideo = await _videoService.loadForConsole('gba');
        } catch (error) {
          _log.w('Libretro GBA video resolution load failed: $error');
        }
      }
      if (!mounted) return;
      setState(() {
        _cores = cores;
        _gbaVideo = gbaVideo;
        _error = null;
      });
    } catch (error, stackTrace) {
      _log.e('Libretro resolution not read', error: error, stackTrace: stackTrace);
      if (mounted) setState(() => _error = error);
    }
  }

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _select(LibretroCoreResolution resolution, String value) async {
    if (_saving != null || value == resolution.current) return;
    setState(() => _saving = resolution.core.id);
    try {
      await _service.setValue(resolution, value);
      await _load();
    } on LibretroCoreOptionStoreException catch (error) {
      _log.w('Libretro resolution not saved: $error');
      _notice(_t('resolutionSessionActive'));
    } catch (error) {
      _log.w('Libretro resolution not saved: $error');
      _notice(_f('resolutionSaveFailed', {'error': error}));
    } finally {
      if (mounted) setState(() => _saving = null);
    }
  }

  String _label(LibretroResolutionChoice choice) {
    if (choice.isNative) return _t('resolutionNative');
    final locale = Localizations.maybeLocaleOf(context) ?? const Locale('en');
    return '×${LibretroResolution.factorText(choice.factor, LibretroLocale.localeKey(locale))}';
  }

  String _selectedGbaScale() {
    final settings = _gbaVideo?.settings ?? LibretroVideoSettings.defaults;
    if (settings.upscaleMode != 'metalfx' || settings.gbaRenderScale == '1') {
      return '1';
    }
    return settings.gbaRenderScale;
  }

  String _gbaScaleLabel(String scale) {
    if (scale == '1') {
      return '${_t('resolutionNative')} · 240 × 160';
    }
    if (scale == 'screen') {
      return _t('resolutionScreenNative');
    }
    final factor = int.tryParse(scale);
    if (factor != null && factor >= 2) {
      return '×$factor · ${240 * factor} × ${160 * factor}';
    }
    return scale;
  }

  String _gbaOutputSummary(String scale) {
    if (scale == '1') {
      return '240 × 160';
    }
    if (scale == 'screen') {
      return '240 × 160 → ${_t('resolutionScreenNative')}';
    }
    final factor = int.tryParse(scale);
    if (factor != null && factor >= 2) {
      return '240 × 160 → ${240 * factor} × ${160 * factor}';
    }
    return '240 × 160';
  }

  Future<void> _selectGbaScale(String scale) async {
    if (_saving != null || scale == _selectedGbaScale()) {
      return;
    }
    setState(() => _saving = 'mgba');
    try {
      final isNative = scale == '1';
      await _videoService.setValue(
        console: 'gba',
        key: LibretroVideoSettings.keyGbaRenderScale,
        value: scale,
      );
      await _videoService.setValue(
        console: 'gba',
        key: LibretroVideoSettings.keyUpscaleMode,
        value: isNative ? 'standard' : 'metalfx',
      );
      await _load();
    } on LibretroVideoSessionActiveException {
      _notice(_t('resolutionSessionActive'));
    } catch (error) {
      _log.w('Libretro GBA render scale not saved: $error');
      _notice(_f('resolutionSaveFailed', {'error': error}));
    } finally {
      if (mounted) {
        setState(() => _saving = null);
      }
    }
  }

  Widget _buildCore(BuildContext context, LibretroCoreResolution resolution) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final name = resolution.core.displayName;
    final multiple = (_cores?.length ?? 0) > 1;
    final title = multiple && LibretroResolutionService.isDefaultFor(resolution.core, widget.console)
        ? _f('coreDefault', {'core': name})
        : name;
    final current = resolution.current;
    final children = <Widget>[
      Text(title, style: theme.textTheme.titleMedium),
      const SizedBox(height: 8),
    ];
    if (resolution.supported) {
      children.addAll(<Widget>[
        Text(_t('settingResolution'), style: theme.textTheme.labelLarge),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final choice in resolution.choices)
              LibretroFocusRing(
                radius: 12,
                child: ChoiceChip(
                  key: ValueKey('libretro-resolution-${resolution.core.id}-${choice.value}'),
                  selected: choice.value == current,
                  onSelected: _saving != null ? null : (_) => unawaited(_select(resolution, choice.value)),
                  label: Text(
                    choice.width > 0 && choice.height > 0
                        ? '${_label(choice)} · ${choice.width} × ${choice.height}'
                        : _label(choice),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          <String>[
            resolution.stored != null
                ? _f('resolutionFromCore', {'core': name})
                : _t('resolutionDefaultNative'),
            _t('resolutionAppliesNextGame'),
            _t('resolutionLoadWarning'),
          ].join(' '),
          style: theme.textTheme.bodySmall,
        ),
        if (resolution.gamesWithOwnValue > 0) ...[
          const SizedBox(height: 4),
          Text(
            _f('resolutionGamesOwn', {'count': resolution.gamesWithOwnValue}),
            key: ValueKey('libretro-resolution-games-${resolution.core.id}'),
            style: theme.textTheme.bodySmall,
          ),
        ],
        const SizedBox(height: 4),
        Text(
          _f(resolution.detected ? 'resolutionValuesDetected' : 'resolutionValuesCatalog', {'core': name}),
          style: muted,
        ),
      ]);
    } else if (widget.console == 'gba' && resolution.core.id == 'mgba') {
      final selectedScale = _selectedGbaScale();
      final gameOverrides = _gbaVideo?.gamesWithOverrides ?? 0;
      children.addAll(<Widget>[
        Text(_t('settingResolution'), style: theme.textTheme.labelLarge),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final scale in LibretroVideoSettings.gbaRenderScaleOrder)
              LibretroFocusRing(
                radius: 12,
                child: ChoiceChip(
                  key: ValueKey('libretro-resolution-mgba-$scale'),
                  selected: scale == selectedScale,
                  onSelected: _saving != null ? null : (_) => unawaited(_selectGbaScale(scale)),
                  label: Text(_gbaScaleLabel(scale)),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          '${_t('resolutionCurrentImage')} : ${_gbaOutputSummary(selectedScale)}',
          key: const ValueKey('libretro-resolution-mgba-output'),
          style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Text(_t('resolutionGbaRenderFooter'), style: theme.textTheme.bodySmall),
        if (gameOverrides > 0) ...[
          const SizedBox(height: 4),
          Text(
            _f('resolutionGamesOwn', {'count': gameOverrides}),
            key: const ValueKey('libretro-resolution-games-mgba'),
            style: muted,
          ),
        ],
      ]);
    } else {
      children.addAll(<Widget>[
        Text(
          _f('resolutionUnsupported', {'core': name}),
          key: ValueKey('libretro-resolution-unsupported-${resolution.core.id}'),
          style: theme.textTheme.labelLarge,
        ),
        const SizedBox(height: 4),
        // The core has the option, but it did not apply to the way it drew
        // at its last launch (PPSSPP in software rendering).
        Text(
          _f(resolution.inapplicableKey != null ? 'resolutionInapplicableFooter' : 'resolutionUnsupportedFooter',
              {'core': name}),
          style: theme.textTheme.bodySmall,
        ),
      ]);
    }
    return Card(
      key: ValueKey('libretro-resolution-core-${resolution.core.id}'),
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cores = _cores;
    return libretroPage(Scaffold(
      appBar: libretroPageAppBar(context, '${_t('resolutionPage')} · $_consoleName'),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
                    child: Text(
                      _f('resolutionConsoleIntro', {'console': _consoleName}),
                      style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        _f('resolutionSaveFailed', {'error': _error}),
                        style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error),
                      ),
                    ),
                  if (cores == null && _error == null)
                    const Padding(
                      padding: EdgeInsets.all(32),
                      child: Center(child: CircularProgressIndicator()),
                    ),
                  if (cores != null) ...[
                    Card(
                      key: const ValueKey('libretro-resolution-video-metal'),
                      margin: const EdgeInsets.only(bottom: 12),
                      child: ListTile(
                        leading: Icon(Icons.display_settings_rounded, color: theme.colorScheme.primary),
                        title: Text(_t('videoMetalPage')),
                        subtitle: Text(
                          _t(
                            LibretroVideoSettings.isGbaConsole(widget.console)
                                ? 'videoMetalCardSubtitle'
                                : 'videoMetalCardSubtitleGeneral',
                          ),
                        ),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () => Navigator.of(context).push<void>(
                          MaterialPageRoute<void>(
                            builder: (_) => LibretroVideoMetalSettingsScreen(console: widget.console),
                          ),
                        ),
                      ),
                    ),
                    if (widget.console == 'nds')
                      Card(
                        key: const ValueKey('libretro-resolution-nds-metal4'),
                        margin: const EdgeInsets.only(bottom: 12),
                        child: ListTile(
                          leading: Icon(Icons.auto_awesome_outlined, color: theme.colorScheme.primary),
                          title: Text(
                            MetalFxInterpolationLocale.text(context, 'dsCardTitle'),
                          ),
                          subtitle: Text(
                            MetalFxInterpolationLocale.text(context, 'dsCardSubtitle'),
                          ),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => Navigator.of(context).push<void>(
                            MaterialPageRoute<void>(
                              builder: (_) => const LibretroDsMetalSettingsScreen(),
                            ),
                          ),
                        ),
                      ),
                    if (widget.console == 'n64')
                      Card(
                        key: const ValueKey('libretro-resolution-n64-metal4'),
                        margin: const EdgeInsets.only(bottom: 12),
                        child: ListTile(
                          leading: Icon(Icons.auto_awesome_outlined, color: theme.colorScheme.primary),
                          title: Text(
                            Localizations.localeOf(context).languageCode.toLowerCase().startsWith('fr')
                                ? 'Mupen64Plus Libretro (Défaut) & Metal 4'
                                : 'Mupen64Plus Libretro (Default) & Metal 4',
                          ),
                          subtitle: Text(
                            Localizations.localeOf(context).languageCode.toLowerCase().startsWith('fr')
                                ? 'Moteur Mupen64Plus-Next Libretro par défaut ; moteur Metal 4 natif en second choix (1×–12×, MetalFX).'
                                : 'Mupen64Plus-Next Libretro engine by default; native Metal 4 engine as second choice (1×–12×, MetalFX).',
                          ),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => Navigator.of(context).push<void>(
                            MaterialPageRoute<void>(
                              builder: (_) => const LibretroN64MetalSettingsScreen(),
                            ),
                          ),
                        ),
                      ),
                    for (final resolution in cores) _buildCore(context, resolution),
                  ],
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
                    child: Text(_t('resolutionInGameHint'), style: theme.textTheme.bodySmall),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ));
  }
}
