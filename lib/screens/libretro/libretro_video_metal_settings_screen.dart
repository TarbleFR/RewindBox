import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/libretro_locale.dart';
import '../../l10n/metal_fx_interpolation_locale.dart';
import '../../services/libretro_core_catalog.dart';
import '../../services/libretro_video_settings_service.dart';
import '../../services/logger_service.dart';
import 'libretro_skin_manager_screen.dart';

/// Console-level Metal 4, OLED 16-bit HDR/EDR, GBA color profile, 2D sharp
/// smoothing / MetalFX Spatial, and opt-in ProMotion Frame Interpolation
/// settings page for every embedded Libretro console.
///
/// Writes to the exact same `LibretroFrontendStore` keys (`video.*`) used by
/// the in-game native menu (`LibretroFrontendMenu.videoSettingsPage`).
class LibretroVideoMetalSettingsScreen extends StatefulWidget {
  const LibretroVideoMetalSettingsScreen({
    super.key,
    required this.console,
    this.service,
  });

  final String console;
  final LibretroVideoSettingsService? service;

  @override
  State<LibretroVideoMetalSettingsScreen> createState() =>
      _LibretroVideoMetalSettingsScreenState();
}

class _LibretroVideoMetalSettingsScreenState
    extends State<LibretroVideoMetalSettingsScreen>
    with LibretroPageNavigation<LibretroVideoMetalSettingsScreen> {
  static final _log = LoggerService.instance;

  late final LibretroVideoSettingsService _service =
      widget.service ?? LibretroVideoSettingsService();

  LibretroVideoSettings _settings = LibretroVideoSettings.defaults;
  LibretroVideoCapabilities _caps = LibretroVideoCapabilities.fallback;
  int _gamesWithOverrides = 0;
  bool _loading = true;
  bool _saving = false;

  String _t(String key) => LibretroLocale.text(context, key);
  String _f(String key, Map<String, Object?> values) =>
      LibretroLocale.formatContext(context, key, values);

  bool get _isGba => LibretroVideoSettings.isGbaConsole(widget.console);

  String get _consoleName =>
      LibretroCoreCatalog.consoles[widget.console]?.name ?? widget.console;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final snap = await _service.loadForConsole(widget.console);
      if (!mounted) return;
      setState(() {
        _settings = snap.settings;
        _caps = snap.capabilities;
        _gamesWithOverrides = snap.gamesWithOverrides;
        _loading = false;
      });
    } catch (error, stackTrace) {
      _log.e('Libretro video settings load failed',
          error: error, stackTrace: stackTrace);
      if (mounted) setState(() => _loading = false);
    }
  }

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _save(
    String key,
    Object? value,
    LibretroVideoSettings next,
  ) async {
    if (_saving) return;
    final previous = _settings;
    setState(() {
      _settings = next;
      _saving = true;
    });
    try {
      await _service.setValue(console: widget.console, key: key, value: value);
    } on LibretroVideoSessionActiveException {
      if (mounted) setState(() => _settings = previous);
      _notice(_t('videoMetalActiveSessionNotice'));
    } catch (error) {
      _log.w('Libretro video setting not saved: $error');
      if (mounted) setState(() => _settings = previous);
      _notice(_f('resolutionSaveFailed', {'error': error}));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _selectUpscaleMode(String mode) async {
    if (_saving) {
      return;
    }
    final promoteGbaScale =
        widget.console == 'gba' && mode == 'metalfx' && _settings.gbaRenderScale == '1';
    final previous = _settings;
    final next = _settings.copyWith(
      upscaleMode: mode,
      gbaRenderScale: promoteGbaScale ? 'screen' : _settings.gbaRenderScale,
    );
    setState(() {
      _settings = next;
      _saving = true;
    });
    try {
      await _service.setValue(
        console: widget.console,
        key: LibretroVideoSettings.keyUpscaleMode,
        value: mode,
      );
      if (promoteGbaScale) {
        await _service.setValue(
          console: widget.console,
          key: LibretroVideoSettings.keyGbaRenderScale,
          value: 'screen',
        );
      }
    } on LibretroVideoSessionActiveException {
      if (mounted) {
        setState(() => _settings = previous);
      }
      _notice(_t('videoMetalActiveSessionNotice'));
    } catch (error) {
      _log.w('Libretro video setting not saved: $error');
      if (mounted) {
        setState(() => _settings = previous);
      }
      _notice(_f('resolutionSaveFailed', {'error': error}));
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  Future<void> _resetDefaults() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await _service.resetConsole(widget.console);
      if (!mounted) return;
      setState(() => _settings = LibretroVideoSettings.defaults);
    } on LibretroVideoSessionActiveException {
      _notice(_t('videoMetalActiveSessionNotice'));
    } catch (error) {
      _log.w('Libretro video settings reset failed: $error');
      _notice(_f('resolutionSaveFailed', {'error': error}));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _sectionCard(
    ThemeData theme,
    String title,
    List<Widget> children, {
    String? footer,
  }) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(title, style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            ...children,
            if (footer != null) ...[
              const SizedBox(height: 6),
              Text(
                footer,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _sliderRow(
    ThemeData theme, {
    required Key sliderKey,
    required String label,
    required String formattedValue,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required ValueChanged<double> onChanged,
    required ValueChanged<double> onChangeEnd,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(child: Text(label, style: theme.textTheme.bodyMedium)),
            Text(formattedValue, style: theme.textTheme.labelMedium),
          ],
        ),
        Slider(
          key: sliderKey,
          value: value.clamp(min, max).toDouble(),
          min: min,
          max: max,
          divisions: divisions,
          onChanged: _saving ? null : onChanged,
          onChangeEnd: _saving ? null : onChangeEnd,
        ),
      ],
    );
  }

  Widget _statusNotice(ThemeData theme, IconData icon, String message,
      {Key? key}) {
    return Padding(
      key: key,
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 16, color: theme.colorScheme.secondary),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final backendParts = <String>[
      _t(_caps.metal4Supported ? 'videoMetal4Active' : 'videoMetal3Fallback'),
      if (_caps.metalDevice.isNotEmpty) _caps.metalDevice,
      '${_caps.maxRefreshRate} Hz',
    ];
    final backendSubtitle = backendParts.join(' · ');

    return libretroPage(
      Scaffold(
        appBar: libretroPageAppBar(
          context,
          '${_t('videoMetalPage')} · $_consoleName',
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 860),
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : SingleChildScrollView(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _f('videoMetalIntro',
                                      {'console': _consoleName}),
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                                if (_gamesWithOverrides > 0) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    _f('videoMetalGamesOwn', {
                                      'count': _gamesWithOverrides,
                                      'console': _consoleName,
                                    }),
                                    key: const ValueKey(
                                        'libretro-video-games-own'),
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: theme.colorScheme.primary,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          // 1. Graphics backend status
                          _sectionCard(
                            theme,
                            _t('videoMetalBackend'),
                            [
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: Icon(
                                  Icons.memory_rounded,
                                  color: theme.colorScheme.primary,
                                ),
                                title: Text(backendSubtitle),
                              ),
                            ],
                          ),

                          // 2. OLED HDR / EDR 16-bit
                          _sectionCard(
                            theme,
                            _t('videoHdrSection'),
                            [
                              SwitchListTile(
                                key: const ValueKey('libretro-video-hdr-switch'),
                                contentPadding: EdgeInsets.zero,
                                title: Text(_t('videoHdrToggle')),
                                value: _settings.hdrEnabled,
                                onChanged: _saving
                                    ? null
                                    : (on) => unawaited(_save(
                                          LibretroVideoSettings.keyHdrEnabled,
                                          on,
                                          _settings.copyWith(hdrEnabled: on),
                                        )),
                              ),
                              if (!_caps.hdrSupported)
                                _statusNotice(
                                  theme,
                                  Icons.info_outline_rounded,
                                  _t('videoHdrUnavailable'),
                                  key: const ValueKey(
                                      'libretro-video-hdr-unavailable'),
                                ),
                              if (_settings.hdrEnabled) ...[
                                _sliderRow(
                                  theme,
                                  sliderKey: const ValueKey(
                                      'libretro-video-hdr-paper-slider'),
                                  label: _t('videoHdrPaperWhite'),
                                  formattedValue:
                                      '${_settings.hdrPaperWhite.round()} nits',
                                  value: _settings.hdrPaperWhite,
                                  min: 100.0,
                                  max: 400.0,
                                  divisions: 15,
                                  onChanged: (v) => setState(() => _settings =
                                      _settings.copyWith(hdrPaperWhite: v)),
                                  onChangeEnd: (v) => unawaited(_save(
                                    LibretroVideoSettings.keyHdrPaperWhite,
                                    v.round(),
                                    _settings.copyWith(hdrPaperWhite: v),
                                  )),
                                ),
                                _sliderRow(
                                  theme,
                                  sliderKey: const ValueKey(
                                      'libretro-video-hdr-peak-slider'),
                                  label: _t('videoHdrPeakNits'),
                                  formattedValue:
                                      '${_settings.hdrPeakNits.round()} nits',
                                  value: _settings.hdrPeakNits,
                                  min: 400.0,
                                  max: 1600.0,
                                  divisions: 12,
                                  onChanged: (v) => setState(() => _settings =
                                      _settings.copyWith(hdrPeakNits: v)),
                                  onChangeEnd: (v) => unawaited(_save(
                                    LibretroVideoSettings.keyHdrPeakNits,
                                    v.round(),
                                    _settings.copyWith(hdrPeakNits: v),
                                  )),
                                ),
                              ],
                            ],
                            footer: _t('videoHdrFooter'),
                          ),

                          // 3. Color profile (GBA LCD / OLED) & grading (GBA only)
                          if (_isGba)
                            _sectionCard(
                              theme,
                              _t('videoColorSection'),
                              [
                                DropdownButtonFormField<String>(
                                  key: ValueKey(
                                      'color_${_settings.colorProfile}'),
                                  initialValue: _settings.colorProfile,
                                  items: [
                                    DropdownMenuItem(
                                      value: 'off',
                                      child: Text(_t('videoColorProfileOff')),
                                    ),
                                    DropdownMenuItem(
                                      value: 'gba_lcd',
                                      child: Text(_t('videoColorProfileGbaLcd')),
                                    ),
                                    DropdownMenuItem(
                                      value: 'gba_oled',
                                      child: Text(_t('videoColorProfileGbaOled')),
                                    ),
                                    DropdownMenuItem(
                                      value: 'handheld_warm',
                                      child: Text(
                                          _t('videoColorProfileHandheldWarm')),
                                    ),
                                  ],
                                  onChanged: _saving
                                      ? null
                                      : (v) {
                                          if (v == null) return;
                                          unawaited(_save(
                                            LibretroVideoSettings.keyColorProfile,
                                            v,
                                            _settings.copyWith(colorProfile: v),
                                          ));
                                        },
                                ),
                                const SizedBox(height: 10),
                                _sliderRow(
                                  theme,
                                  sliderKey: const ValueKey(
                                      'libretro-video-gamma-slider'),
                                  label: _t('videoGamma'),
                                  formattedValue:
                                      _settings.gamma.toStringAsFixed(2),
                                  value: _settings.gamma,
                                  min: 0.70,
                                  max: 1.50,
                                  divisions: 16,
                                  onChanged: (v) => setState(() =>
                                      _settings = _settings.copyWith(gamma: v)),
                                  onChangeEnd: (v) => unawaited(_save(
                                    LibretroVideoSettings.keyGamma,
                                    double.parse(v.toStringAsFixed(2)),
                                    _settings.copyWith(gamma: v),
                                  )),
                                ),
                                _sliderRow(
                                  theme,
                                  sliderKey: const ValueKey(
                                      'libretro-video-contrast-slider'),
                                  label: _t('videoContrast'),
                                  formattedValue:
                                      _settings.contrast.toStringAsFixed(2),
                                  value: _settings.contrast,
                                  min: 0.75,
                                  max: 1.35,
                                  divisions: 12,
                                  onChanged: (v) => setState(() => _settings =
                                      _settings.copyWith(contrast: v)),
                                  onChangeEnd: (v) => unawaited(_save(
                                    LibretroVideoSettings.keyContrast,
                                    double.parse(v.toStringAsFixed(2)),
                                    _settings.copyWith(contrast: v),
                                  )),
                                ),
                                _sliderRow(
                                  theme,
                                  sliderKey: const ValueKey(
                                      'libretro-video-saturation-slider'),
                                  label: _t('videoSaturation'),
                                  formattedValue:
                                      _settings.saturation.toStringAsFixed(2),
                                  value: _settings.saturation,
                                  min: 0.50,
                                  max: 1.50,
                                  divisions: 20,
                                  onChanged: (v) => setState(() => _settings =
                                      _settings.copyWith(saturation: v)),
                                  onChangeEnd: (v) => unawaited(_save(
                                    LibretroVideoSettings.keySaturation,
                                    double.parse(v.toStringAsFixed(2)),
                                    _settings.copyWith(saturation: v),
                                  )),
                                ),
                              ],
                              footer: _t('videoColorFooter'),
                            ),

                          // 4. Upscaling: full 2D/HD 2D/MetalFX on GBA; MetalFX Spatial switch only elsewhere
                          if (_isGba)
                            _sectionCard(
                              theme,
                              _t('videoUpscaleSection'),
                              [
                                DropdownButtonFormField<String>(
                                  key: ValueKey('up_${_settings.upscaleMode}'),
                                  initialValue: _settings.upscaleMode,
                                  items: [
                                    DropdownMenuItem(
                                      value: 'standard',
                                      child: Text(_t('videoUpscaleStandard')),
                                    ),
                                    DropdownMenuItem(
                                      value: 'sharp_2d',
                                      child: Text(_t('videoUpscaleSharp2d')),
                                    ),
                                    DropdownMenuItem(
                                      value: 'hd_2d',
                                      child: Text(_t('videoUpscaleHd2d')),
                                    ),
                                    DropdownMenuItem(
                                      value: 'metalfx',
                                      child: Text(_t('videoUpscaleMetalFx')),
                                    ),
                                  ],
                                  onChanged: _saving
                                      ? null
                                      : (v) {
                                          if (v == null) return;
                                          unawaited(_selectUpscaleMode(v));
                                        },
                                ),
                                if (!_caps.metalFXSupported)
                                  _statusNotice(
                                    theme,
                                    Icons.info_outline_rounded,
                                    _t('metalFXUnavailable'),
                                    key: const ValueKey(
                                        'libretro-video-metalfx-unavailable'),
                                  ),
                              ],
                              footer: _t('videoUpscaleFooter'),
                            )
                          else
                            _sectionCard(
                              theme,
                              _t('metalFXUpscaling'),
                              [
                                SwitchListTile(
                                  key: const ValueKey(
                                      'libretro-video-metalfx-switch'),
                                  contentPadding: EdgeInsets.zero,
                                  title: Text(_t('videoUpscaleMetalFx')),
                                  value: _settings.upscaleMode == 'metalfx',
                                  onChanged: (_saving || !_caps.metalFXSupported)
                                      ? null
                                      : (on) => unawaited(_selectUpscaleMode(
                                          on ? 'metalfx' : 'standard')),
                                ),
                                if (!_caps.metalFXSupported)
                                  _statusNotice(
                                    theme,
                                    Icons.info_outline_rounded,
                                    _t('metalFXUnavailable'),
                                    key: const ValueKey(
                                        'libretro-video-metalfx-unavailable'),
                                  ),
                              ],
                              footer: _t('videoMetalFxFooter'),
                            ),

                          // 5. Frame Interpolation (ProMotion 60 -> 120 Hz, OFF by default)
                          _sectionCard(
                            theme,
                            _t('videoFrameInterpSection'),
                            [
                              DropdownButtonFormField<String>(
                                key: ValueKey('fi_${_settings.frameInterp}'),
                                initialValue: _settings.frameInterp,
                                items: [
                                  DropdownMenuItem(
                                    value: 'off',
                                    child: Text(_t('videoFrameInterpOff')),
                                  ),
                                  DropdownMenuItem(
                                    value: 'auto',
                                    child: Text(_t('videoFrameInterpAuto')),
                                  ),
                                  DropdownMenuItem(
                                    value: 'metalfx',
                                    child: Text(_t('videoFrameInterpMetalFx')),
                                  ),
                                  DropdownMenuItem(
                                    value: 'videotoolbox',
                                    child: Text(
                                        _t('videoFrameInterpVideoToolbox')),
                                  ),
                                ],
                                onChanged: _saving
                                    ? null
                                    : (v) {
                                        if (v == null) return;
                                        unawaited(_save(
                                          LibretroVideoSettings.keyFrameInterp,
                                          v,
                                          _settings.copyWith(frameInterp: v),
                                        ));
                                      },
                              ),
                              if (!_caps.frameInterpSupported)
                                _statusNotice(
                                  theme,
                                  Icons.info_outline_rounded,
                                  _t('videoFrameInterpUnavailable'),
                                  key: const ValueKey(
                                      'libretro-video-fi-unavailable'),
                                )
                              else if (_caps.maxRefreshRate > 0 && _caps.maxRefreshRate < 100)
                                _statusNotice(
                                  theme,
                                  Icons.speed_rounded,
                                  '${MetalFxInterpolationLocale.text(context, 'proMotionUnsupportedPhone')} — ${_f('videoFrameInterpNeeds120Hz', {'hz': _caps.maxRefreshRate})}',
                                  key: const ValueKey(
                                      'libretro-video-fi-low-refresh'),
                                ),
                              if (_settings.frameInterp != 'off') ...[
                                const SizedBox(height: 10),
                                Builder(
                                  builder: (context) {
                                    final supports120Hz =
                                        _caps.maxRefreshRate <= 0 ||
                                        _caps.maxRefreshRate >= 100;
                                    final effectiveHz =
                                        (!supports120Hz &&
                                                _settings.frameInterpTargetHz >= 100)
                                            ? 60
                                            : _settings.frameInterpTargetHz;
                                    return DropdownButtonFormField<int>(
                                      key: ValueKey(
                                          'fi_hz_${effectiveHz}_$supports120Hz'),
                                      initialValue: effectiveHz,
                                      decoration: InputDecoration(
                                        labelText: _t('videoFrameInterpTargetHz'),
                                      ),
                                      items: [
                                        DropdownMenuItem(
                                          value: 120,
                                          enabled: supports120Hz,
                                          child: Text(
                                            supports120Hz
                                                ? _t('videoFrameInterp120Hz')
                                                : '${_t('videoFrameInterp120Hz')} — ${MetalFxInterpolationLocale.text(context, 'proMotionUnsupportedPhone')}',
                                            style: supports120Hz
                                                ? null
                                                : TextStyle(color: theme.disabledColor),
                                          ),
                                        ),
                                        DropdownMenuItem(
                                          value: 60,
                                          child: Text(_t('videoFrameInterp60Hz')),
                                        ),
                                      ],
                                      onChanged: _saving
                                          ? null
                                          : (v) {
                                              if (v == null ||
                                                  (v >= 100 && !supports120Hz)) {
                                                return;
                                              }
                                              unawaited(_save(
                                                LibretroVideoSettings
                                                    .keyFrameInterpTargetHz,
                                                v,
                                                _settings.copyWith(
                                                    frameInterpTargetHz: v),
                                              ));
                                            },
                                    );
                                  },
                                ),
                                SwitchListTile(
                                  key: const ValueKey(
                                      'libretro-video-fi-flicker-switch'),
                                  contentPadding: EdgeInsets.zero,
                                  title:
                                      Text(_t('videoFrameInterpFlickerGuard')),
                                  value: _settings.frameInterpFlickerGuard,
                                  onChanged: _saving
                                      ? null
                                      : (on) => unawaited(_save(
                                            LibretroVideoSettings
                                                .keyFrameInterpFlickerGuard,
                                            on,
                                            _settings.copyWith(
                                                frameInterpFlickerGuard: on),
                                          )),
                                ),
                              ],
                            ],
                            footer: _t('videoFrameInterpFooter'),
                          ),

                          // 6. Restore defaults
                          const SizedBox(height: 4),
                          LibretroFocusRing(
                            radius: 12,
                            child: OutlinedButton(
                              key: const ValueKey('libretro-video-reset-button'),
                              onPressed:
                                  _saving ? null : () => unawaited(_resetDefaults()),
                              child: Text(_f('videoMetalResetConsole',
                                  {'console': _consoleName})),
                            ),
                          ),
                        ],
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
