import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../l10n/metal_fx_interpolation_locale.dart';
import '../../l10n/metal_settings_locale.dart';
import '../../services/armsx2_settings_service.dart';

/// Complete PlayStation 2 (ARMSX2) Metal & Vulkan Graphics Settings screen.
///
/// Metal (`Renderer = 17`) is the default renderer on iOS. Users can tune every
/// Metal / GS parameter and switch back and forth between Metal, Vulkan
/// (MoltenVK) and Software directly from RewindBox settings.
class Armsx2MetalSettingsScreen extends StatefulWidget {
  const Armsx2MetalSettingsScreen({
    super.key,
    this.rootOverride,
    this.availabilityOverride,
  });

  final Directory? rootOverride;
  final Armsx2GraphicsAvailability? availabilityOverride;

  static Future<void> open(BuildContext context) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => const Armsx2MetalSettingsScreen(),
      ),
    );
  }

  @override
  State<Armsx2MetalSettingsScreen> createState() =>
      _Armsx2MetalSettingsScreenState();
}

class _Armsx2MetalSettingsScreenState extends State<Armsx2MetalSettingsScreen> {
  Armsx2GraphicsSettings _s = Armsx2GraphicsSettings.defaults;
  Armsx2GraphicsAvailability _avail = Armsx2GraphicsAvailability.unknown;
  bool _loading = true;
  bool _saving = false;
  int _pendingSaves = 0;

  String _tr(String fr, String en) => MetalSettingsLocale.translate(context, en, fr);
  String _mfx(String key) => MetalFxInterpolationLocale.text(context, key);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final settingsFuture = Armsx2SettingsService.load(
      rootOverride: widget.rootOverride,
    );
    final availabilityFuture = widget.availabilityOverride != null
        ? Future<Armsx2GraphicsAvailability>.value(widget.availabilityOverride)
        : Armsx2SettingsService.availability();
    final results = await Future.wait<Object>([
      settingsFuture,
      availabilityFuture,
    ]);
    if (!mounted) return;
    setState(() {
      _s = results[0] as Armsx2GraphicsSettings;
      _avail = results[1] as Armsx2GraphicsAvailability;
      _loading = false;
    });
  }

  Future<void> _update(Armsx2GraphicsSettings next) async {
    setState(() {
      _s = next;
      _pendingSaves++;
      _saving = true;
    });
    try {
      await Armsx2SettingsService.save(next, rootOverride: widget.rootOverride);
    } finally {
      _pendingSaves--;
      if (mounted && _pendingSaves <= 0) {
        _pendingSaves = 0;
        setState(() => _saving = false);
      }
    }
  }

  Future<void> _resetDefaults() async {
    final next = await Armsx2SettingsService.resetToDefaults(
      rootOverride: widget.rootOverride,
    );
    if (!mounted) return;
    setState(() => _s = next);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          _tr(
            'Paramètres ARMSX2 réinitialisés (Metal par défaut).',
            'ARMSX2 graphics settings reset (Metal default).',
          ),
        ),
      ),
    );
  }

  Widget _sectionHeader(String title, IconData icon) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 20, 4, 8),
      child: Row(
        children: [
          Icon(icon, size: 18, color: theme.colorScheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              style: theme.textTheme.titleSmall?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _card(List<Widget> children) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) const Divider(height: 1),
            children[i],
          ],
        ],
      ),
    );
  }

  Widget _switchRow({
    required String title,
    String? subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return SwitchListTile.adaptive(
      title: Text(title),
      subtitle: subtitle != null ? Text(subtitle) : null,
      value: value,
      onChanged: onChanged,
    );
  }

  Widget _dropdownRow<T>({
    required String title,
    String? subtitle,
    required T value,
    required List<(T, String)> items,
    required ValueChanged<T> onChanged,
  }) {
    final effective = items.any((item) => item.$1 == value)
        ? value
        : items.first.$1;
    return ListTile(
      title: Text(title),
      subtitle: subtitle != null ? Text(subtitle) : null,
      trailing: DropdownButton<T>(
        value: effective,
        underline: const SizedBox.shrink(),
        alignment: AlignmentDirectional.centerEnd,
        items: [
          for (final item in items)
            DropdownMenuItem<T>(
              value: item.$1,
              child: Text(item.$2),
            ),
        ],
        onChanged: (next) {
          if (next != null) onChanged(next);
        },
      ),
    );
  }

  Widget _intSliderRow({
    required String title,
    String? subtitle,
    required int value,
    required int min,
    required int max,
    int? divisions,
    String suffix = '',
    required ValueChanged<int> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ),
              Text(
                '$value$suffix',
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  color: Theme.of(context).colorScheme.primary,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          if (subtitle != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                subtitle,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          Slider(
            value: value.clamp(min, max).toDouble(),
            min: min.toDouble(),
            max: max.toDouble(),
            divisions: divisions ?? (max - min),
            label: '$value$suffix',
            onChanged: (v) => onChanged(v.round()),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusCard() {
    final theme = Theme.of(context);
    Widget chip(String label, bool ok) => Chip(
      avatar: Icon(
        ok ? Icons.check_circle : Icons.info_outline,
        size: 16,
        color: ok ? Colors.green : theme.colorScheme.onSurfaceVariant,
      ),
      label: Text(label),
      visualDensity: VisualDensity.compact,
    );

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.memory, color: theme.colorScheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _avail.gpuName.isNotEmpty
                        ? _avail.gpuName
                        : _tr('GPU Apple Metal', 'Apple Metal GPU'),
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                chip(_tr('Metal natif (Défaut)', 'Native Metal (Default)'), _avail.metalAvailable),
                chip(
                  _tr('MetalFX Spatial', 'MetalFX Spatial'),
                  _avail.metalFXAvailable,
                ),
                chip(
                  _tr('Vulkan (MoltenVK)', 'Vulkan (MoltenVK)'),
                  _avail.moltenVKAvailable,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRendererCard() {
    final theme = Theme.of(context);
    final isMetal = _s.renderer == Armsx2Renderer.metal;
    final isVulkan = _s.renderer == Armsx2Renderer.vulkan;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _tr('Moteur graphique actif', 'Active Graphics Renderer'),
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _tr(
                'Metal est le moteur natif par défaut. Vous pouvez basculer à tout moment vers Vulkan (via MoltenVK embarqué) ou le rendu logiciel.',
                'Metal is the native default renderer. You can switch back and forth to Vulkan (via bundled MoltenVK) or Software at any time.',
              ),
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<Armsx2Renderer>(
                key: const ValueKey('armsx2-renderer-selector'),
                segments: [
                  ButtonSegment<Armsx2Renderer>(
                    value: Armsx2Renderer.metal,
                    label: Text(_tr('Metal (Défaut)', 'Metal (Default)')),
                    icon: const Icon(Icons.auto_awesome),
                  ),
                  ButtonSegment<Armsx2Renderer>(
                    value: Armsx2Renderer.vulkan,
                    label: const Text('Vulkan'),
                    icon: const Icon(Icons.layers_outlined),
                  ),
                  ButtonSegment<Armsx2Renderer>(
                    value: Armsx2Renderer.software,
                    label: Text(_tr('Logiciel', 'Software')),
                    icon: const Icon(Icons.developer_board_outlined),
                  ),
                ],
                selected: <Armsx2Renderer>{_s.renderer},
                onSelectionChanged: (selection) {
                  if (selection.isEmpty) return;
                  unawaited(_update(_s.copyWith(renderer: selection.first)));
                },
              ),
            ),
            const SizedBox(height: 10),
            Text(
              isMetal
                  ? _mfx('ps2MetalModeNote')
                  : isVulkan
                  ? (_avail.moltenVKAvailable
                        ? _tr(
                            'Mode Vulkan (MoltenVK) : utilise MoltenVK embarqué, FSR 1 / SGSR et le niveau de blending Moyen.',
                            'Vulkan (MoltenVK) mode: uses bundled MoltenVK, FSR 1 / SGSR and Medium blending.',
                          )
                        : _tr(
                            'Attention : MoltenVK n’a pas été détecté sur cet appareil ; ARMSX2 reviendra automatiquement sur Metal au lancement.',
                            'Note: MoltenVK was not detected in this bundle; ARMSX2 will fall back to Metal on launch.',
                          ))
                  : _tr(
                      'Mode Logiciel : rendu CPU exact pour contourner certains bugs matériels (plus lent).',
                      'Software mode: accurate CPU rendering to work around hardware bugs (slower).',
                    ),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isMetal = _s.renderer == Armsx2Renderer.metal;
    final isVulkan = _s.renderer == Armsx2Renderer.vulkan;
    final isSoftware = _s.renderer == Armsx2Renderer.software;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _tr('PS2 · Paramètres Metal & Vulkan', 'PS2 · Metal & Vulkan Settings'),
        ),
        actions: [
          if (_saving)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12),
              child: Center(
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
          IconButton(
            key: const ValueKey('armsx2-settings-reset'),
            tooltip: _tr('Réinitialiser par défaut', 'Reset to defaults'),
            icon: const Icon(Icons.restart_alt),
            onPressed: _loading ? null : _resetDefaults,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              children: [
                _buildStatusCard(),
                _buildRendererCard(),

                // 1. Frame pacing & Threading
                _sectionHeader(
                  _tr('Synchronisation & Threading GS', 'Frame Pacing & GS Threading'),
                  Icons.speed_outlined,
                ),
                _card([
                  _dropdownRow<int>(
                    title: _tr('Thread GS séparé', 'GS Split Thread'),
                    subtitle: _tr(
                      'Sépare l’analyse GIF et le dessin GPU (au prochain lancement)',
                      'Splits GIF parsing and GPU drawing threads (applies on next launch)',
                    ),
                    value: _s.gsSplitChoice,
                    items: [
                      (0, _tr('Automatique', 'Auto')),
                      (1, _tr('Activé', 'On')),
                      (2, _tr('Désactivé', 'Off')),
                    ],
                    onChanged: (v) => unawaited(_update(_s.copyWith(gsSplitChoice: v))),
                  ),
                  _switchRow(
                    title: _tr('MTGS synchrone', 'Synchronous MTGS'),
                    subtitle: _tr(
                      'Synchronise le thread GS sur le CPU (débogage / compatibilité)',
                      'Locks GS thread to CPU thread (debugging / compatibility)',
                    ),
                    value: _s.synchronousMtgs,
                    onChanged: (v) => unawaited(_update(_s.copyWith(synchronousMtgs: v))),
                  ),
                  _switchRow(
                    title: 'VSync',
                    subtitle: _tr(
                      'Synchronisation verticale (au prochain lancement)',
                      'Vertical sync (applies on next launch)',
                    ),
                    value: _s.vsyncEnable,
                    onChanged: (v) => unawaited(_update(_s.copyWith(vsyncEnable: v))),
                  ),
                  _switchRow(
                    title: _tr(
                      'Désactiver présentation Mailbox',
                      'Disable Mailbox Presentation',
                    ),
                    subtitle: _tr(
                      'Force FIFO au lieu de Mailbox (au prochain lancement)',
                      'Forces FIFO instead of Mailbox (applies on next launch)',
                    ),
                    value: _s.disableMailboxPresentation,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(disableMailboxPresentation: v))),
                  ),
                  _intSliderRow(
                    title: _tr('Taille de la file VSync', 'VSync Queue Size'),
                    subtitle: _tr(
                      'Plus bas = moins de latence ; défaut ARMSX2 : 2',
                      'Lower reduces input lag; ARMSX2 default: 2',
                    ),
                    value: _s.vsyncQueueSize,
                    min: 0,
                    max: 16,
                    onChanged: (v) => unawaited(_update(_s.copyWith(vsyncQueueSize: v))),
                  ),
                  _switchRow(
                    title: _tr('Ignorer les images dupliquées', 'Skip Duplicate Frames'),
                    value: _s.skipDuplicateFrames,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(skipDuplicateFrames: v))),
                  ),
                  _switchRow(
                    title: _tr(
                      'Synchroniser à la fréquence écran',
                      'Sync to Host Refresh Rate',
                    ),
                    value: _s.syncToHostRefreshRate,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(syncToHostRefreshRate: v))),
                  ),
                ]),

                // 2. Resolution & Upscaling
                _sectionHeader(
                  _tr('Résolution & Upscaling Metal', 'Resolution & Metal Upscaling'),
                  Icons.high_quality_outlined,
                ),
                _card([
                  _dropdownRow<double>(
                    title: _tr('Résolution interne', 'Internal Resolution'),
                    value: _s.upscaleMultiplier,
                    items: const [
                      (0.25, '0.25×'),
                      (0.5, '0.5×'),
                      (0.75, '0.75×'),
                      (1.0, '1× (Native)'),
                      (1.25, '1.25×'),
                      (1.5, '1.5×'),
                      (1.75, '1.75×'),
                      (2.0, '2× (720p)'),
                      (2.25, '2.25×'),
                      (2.5, '2.5×'),
                      (2.75, '2.75×'),
                      (3.0, '3× (1080p)'),
                      (3.5, '3.5×'),
                      (4.0, '4× (1440p)'),
                      (5.0, '5×'),
                      (6.0, '6× (4K)'),
                      (8.0, '8×'),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(upscaleMultiplier: v))),
                  ),
                  _switchRow(
                    title: _tr(
                      'Multiplicateurs fractionnaires étendus',
                      'Extended Upscaling Multipliers',
                    ),
                    value: _s.extendedUpscalingMultipliers,
                    onChanged: (v) => unawaited(
                      _update(_s.copyWith(extendedUpscalingMultipliers: v)),
                    ),
                  ),
                  _dropdownRow<int>(
                    title: _mfx('ps2UpscalerTitle'),
                    subtitle: isMetal
                        ? _mfx('ps2UpscalerSubtitleMetal')
                        : isVulkan
                        ? _mfx('ps2UpscalerSubtitleVulkan')
                        : null,
                    value: _s.upscaler,
                    items: [
                      (0, _mfx('ps2UpscalerOff')),
                      (1, 'MetalFX Spatial (Metal)'),
                      (2, 'AMD FSR 1 (Vulkan)'),
                      (3, 'Snapdragon SGSR (Vulkan)'),
                      (4, 'Snapdragon SGSR Edge (Vulkan)'),
                    ],
                    onChanged: (v) => unawaited(_update(_s.copyWith(upscaler: v))),
                  ),
                  if (isMetal || _s.upscaler == 1)
                    _dropdownRow<int>(
                      title: _tr('Qualité MetalFX', 'MetalFX Quality'),
                      subtitle: _tr(
                        'Échelle cible MetalFX Spatial (ARMSX2 2.7)',
                        'MetalFX Spatial target scale (ARMSX2 2.7)',
                      ),
                      value: _s.metalFXQuality,
                      items: [
                        (0, _tr('Maximal (100 %)', 'Sharpest (100%)')),
                        (1, _tr('Équilibré (85 %, Défaut)', 'Balanced (85%, Default)')),
                        (2, _tr('Économie (70 %)', 'Coolest (70%)')),
                      ],
                      onChanged: (v) =>
                          unawaited(_update(_s.copyWith(metalFXQuality: v))),
                    ),
                  _dropdownRow<int>(
                    title: _tr('Upscaling textures RAISR', 'RAISR Texture Upscaling'),
                    value: _s.textureUpscale,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, 'RAISR 2×'),
                      (2, 'RAISR 4×'),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(textureUpscale: v))),
                  ),
                  _switchRow(
                    title: _tr('Mise à l’échelle entière', 'Integer Scaling'),
                    value: _s.integerScaling,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(integerScaling: v))),
                  ),
                  _switchRow(
                    title: _tr('Rogner les bords upscalés', 'Trim Upscaled Edges'),
                    value: _s.trimUpscaledEdges,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(trimUpscaledEdges: v))),
                  ),
                ]),

                // 3. Filtering & Post-processing
                _sectionHeader(
                  _tr('Filtrage & Post-traitement', 'Texture Filtering & Post-Processing'),
                  Icons.tune_outlined,
                ),
                _card([
                  _dropdownRow<int>(
                    title: _tr('Filtrage bilinéaire', 'Bilinear Filtering'),
                    value: _s.filter,
                    items: [
                      (0, _tr('Plus proche', 'Nearest')),
                      (1, _tr('Bilinéaire (Forcé)', 'Bilinear (Forced)')),
                      (2, _tr('Bilinéaire (PS2 · Défaut)', 'Bilinear (PS2 · Default)')),
                      (3, _tr('Bilinéaire (Hors sprites)', 'Bilinear (Excl. Sprite)')),
                    ],
                    onChanged: (v) => unawaited(_update(_s.copyWith(filter: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Filtrage trilinéaire', 'Trilinear Filtering'),
                    value: _s.triFilter,
                    items: [
                      (-1, _tr('Automatique', 'Automatic')),
                      (0, _tr('Désactivé', 'Off')),
                      (1, 'PS2'),
                      (2, _tr('Forcé', 'Forced')),
                    ],
                    onChanged: (v) => unawaited(_update(_s.copyWith(triFilter: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Filtrage anisotrope', 'Anisotropic Filtering'),
                    value: _s.maxAnisotropy,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (2, '2×'),
                      (4, '4×'),
                      (8, '8×'),
                      (16, '16×'),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(maxAnisotropy: v))),
                  ),
                  _switchRow(
                    title: _tr('Mipmapping matériel', 'Hardware Mipmapping'),
                    value: _s.hwMipmap,
                    onChanged: (v) => unawaited(_update(_s.copyWith(hwMipmap: v))),
                  ),
                  _switchRow(
                    title: _tr('Anti-aliasing FXAA', 'FXAA Anti-Aliasing'),
                    value: _s.fxaa,
                    onChanged: (v) => unawaited(_update(_s.copyWith(fxaa: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Mode netteté CAS', 'CAS Sharpening Mode'),
                    value: _s.casMode,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, _tr('Netteté uniquement', 'Sharpen Only')),
                      (2, _tr('Netteté + Redimensionnement', 'Sharpen & Resize')),
                    ],
                    onChanged: (v) => unawaited(_update(_s.copyWith(casMode: v))),
                  ),
                  _intSliderRow(
                    title: _tr('Netteté CAS', 'CAS Sharpness'),
                    value: _s.casSharpness,
                    min: 0,
                    max: 100,
                    divisions: 20,
                    suffix: '%',
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(casSharpness: v))),
                  ),
                  if (isVulkan || _s.upscaler == 2)
                    _intSliderRow(
                      title: _tr('Netteté AMD FSR 1', 'AMD FSR 1 Sharpness'),
                      value: _s.fsrSharpness,
                      min: 0,
                      max: 100,
                      divisions: 20,
                      suffix: '%',
                      onChanged: (v) =>
                          unawaited(_update(_s.copyWith(fsrSharpness: v))),
                    ),
                  if (isVulkan || _s.upscaler == 3 || _s.upscaler == 4)
                    _intSliderRow(
                      title: _tr('Netteté SGSR', 'SGSR Sharpness'),
                      value: _s.sgsrSharpness,
                      min: 0,
                      max: 100,
                      divisions: 20,
                      suffix: '%',
                      onChanged: (v) =>
                          unawaited(_update(_s.copyWith(sgsrSharpness: v))),
                    ),
                  _dropdownRow<int>(
                    title: _tr('Shader TV intégré', 'Built-in TV Shader'),
                    value: _s.tvShader,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, 'Scanline'),
                      (2, 'Diagonal'),
                      (3, 'Triangular'),
                      (4, 'Wave'),
                      (5, 'Lottes CRT'),
                      (6, '4×RGSS'),
                      (7, 'N×AGSS'),
                    ],
                    onChanged: (v) => unawaited(_update(_s.copyWith(tvShader: v))),
                  ),
                ]),

                // 4. Metal / Vulkan Pipeline & GPU Precision
                _sectionHeader(
                  _tr('Pipeline Metal / Vulkan & Précision GPU', 'Metal / Vulkan Pipeline & GPU Precision'),
                  Icons.developer_mode_outlined,
                ),
                _card([
                  _dropdownRow<int>(
                    title: _tr('Précision du blending', 'Blending Accuracy'),
                    subtitle: _tr(
                      'Moyen (2) est distinct uniquement sous Vulkan',
                      'Medium (2) is distinct only under Vulkan',
                    ),
                    value: _s.accurateBlendingUnit,
                    items: [
                      (0, _tr('Minimum', 'Minimum')),
                      (1, _tr('Basique (Défaut)', 'Basic (Default)')),
                      (2, _tr('Moyen (Vulkan)', 'Medium (Vulkan)')),
                      (3, _tr('Élevé', 'High')),
                      (4, _tr('Complet', 'Full')),
                      (5, _tr('Maximum', 'Maximum')),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(accurateBlendingUnit: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Tramage PS2 (Dithering)', 'PS2 Dithering'),
                    value: _s.ditheringPs2,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, _tr('Non mis à l’échelle', 'Unscaled')),
                      (2, _tr('Mis à l’échelle (Défaut)', 'Scaled (Default)')),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(ditheringPs2: v))),
                  ),
                  _switchRow(
                    title: _tr('Test alpha précis (HW)', 'Accurate Alpha Test (HW)'),
                    value: _s.hwAccurateAlphaTest,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(hwAccurateAlphaTest: v))),
                  ),
                  _switchRow(
                    title: _tr('Anti-aliasing AA1 matériel', 'Hardware AA1 Anti-Aliasing'),
                    value: _s.hwAa1,
                    onChanged: (v) => unawaited(_update(_s.copyWith(hwAa1: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Mode téléchargement GPU', 'Hardware Download Mode'),
                    value: _s.hwDownloadMode,
                    items: [
                      (0, _tr('Précis (Défaut)', 'Accurate (Default)')),
                      (1, _tr('Complet forcé', 'Force Full')),
                      (2, _tr('Sans readbacks', 'No Readbacks')),
                      (3, _tr('Non synchronisé', 'Unsynchronized')),
                      (4, _tr('Désactivé', 'Disabled')),
                      (5, _tr('Asynchrone', 'Asynchronous')),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(hwDownloadMode: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Préchargement des textures', 'Texture Preloading'),
                    value: _s.texturePreloading,
                    items: [
                      (0, _tr('Aucun', 'None')),
                      (1, _tr('Partiel', 'Partial')),
                      (2, _tr('Complet (Défaut)', 'Full (Hash Cache)')),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(texturePreloading: v))),
                  ),
                  _switchRow(
                    title: _tr('Spin GPU pour les readbacks', 'Spin GPU During Readbacks'),
                    value: _s.hwSpinGpuForReadbacks,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(hwSpinGpuForReadbacks: v))),
                  ),
                  _switchRow(
                    title: _tr('Spin CPU pour les readbacks', 'Spin CPU During Readbacks'),
                    value: _s.hwSpinCpuForReadbacks,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(hwSpinCpuForReadbacks: v))),
                  ),
                  _switchRow(
                    title: _tr('Désactiver le cache de shaders', 'Disable Shader Cache'),
                    subtitle: _tr(
                      'S’applique au prochain lancement',
                      'Applies on next launch',
                    ),
                    value: _s.disableShaderCache,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(disableShaderCache: v))),
                  ),
                  _switchRow(
                    title: _tr(
                      'Précompiler les pipelines Metal / Vulkan',
                      'Precompile Metal / Vulkan Pipelines',
                    ),
                    subtitle: _tr(
                      'Réduit les saccades au démarrage (au prochain lancement)',
                      'Reduces runtime shader stutters (next launch)',
                    ),
                    value: _s.precompilePipelines,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(precompilePipelines: v))),
                  ),
                  _switchRow(
                    title: _tr(
                      'Désactiver Framebuffer Fetch',
                      'Disable Framebuffer Fetch',
                    ),
                    subtitle: _tr(
                      'Option pipeline Metal/TBDR (au prochain lancement)',
                      'Metal/TBDR pipeline option (next launch)',
                    ),
                    value: _s.disableFramebufferFetch,
                    onChanged: (v) => unawaited(
                      _update(_s.copyWith(disableFramebufferFetch: v)),
                    ),
                  ),
                  _switchRow(
                    title: _tr(
                      'Fusionner les passes de rendu',
                      'Coalesce Render Passes',
                    ),
                    subtitle: _tr(
                      'Réduit les changements de render pass GPU (au prochain lancement)',
                      'Reduces GPU render pass transitions (next launch)',
                    ),
                    value: _s.coalesceRenderPasses,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(coalesceRenderPasses: v))),
                  ),
                  _switchRow(
                    title: _tr(
                      'Désactiver Vertex Shader Expand',
                      'Disable Vertex Shader Expand',
                    ),
                    subtitle: _tr(
                      'Option géométrie Metal/Vulkan (au prochain lancement)',
                      'Metal/Vulkan geometry option (next launch)',
                    ),
                    value: _s.disableVertexShaderExpand,
                    onChanged: (v) => unawaited(
                      _update(_s.copyWith(disableVertexShaderExpand: v)),
                    ),
                  ),
                  _switchRow(
                    title: 'Rasterizer Order Views (HWROV)',
                    subtitle: _tr(
                      'Blending ordonné matériel (au prochain lancement)',
                      'Hardware rasterizer-ordered blending (next launch)',
                    ),
                    value: _s.hwRov,
                    onChanged: (v) => unawaited(_update(_s.copyWith(hwRov: v))),
                  ),
                  if (isVulkan || _s.hwRovBarriersVk)
                    _switchRow(
                      title: _tr('Barrières ROV Vulkan', 'Vulkan ROV Barriers'),
                      value: _s.hwRovBarriersVk,
                      onChanged: (v) =>
                          unawaited(_update(_s.copyWith(hwRovBarriersVk: v))),
                    ),
                  _dropdownRow<int>(
                    title: _tr(
                      'Forcer les barrières de textures',
                      'Override Texture Barriers',
                    ),
                    value: _s.overrideTextureBarriers,
                    items: [
                      (-1, _tr('Automatique', 'Automatic')),
                      (0, _tr('Désactivé', 'Off')),
                      (1, _tr('Activé', 'On')),
                    ],
                    onChanged: (v) => unawaited(
                      _update(_s.copyWith(overrideTextureBarriers: v)),
                    ),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Mode retour de profondeur', 'Depth Feedback Mode'),
                    value: _s.depthFeedbackMode,
                    items: [
                      (0, _tr('Aucun', 'None')),
                      (1, _tr('Automatique (Défaut)', 'Automatic (Default)')),
                      (2, 'Depth'),
                      (3, 'Depth as RT'),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(depthFeedbackMode: v))),
                  ),
                ]),

                // 5. Display & PCRTC
                _sectionHeader(
                  _tr('Affichage & PCRTC', 'Display & PCRTC'),
                  Icons.aspect_ratio_outlined,
                ),
                _card([
                  _dropdownRow<String>(
                    title: _tr('Format d’écran', 'Aspect Ratio'),
                    value: _s.aspectRatio,
                    items: [
                      ('Auto 4:3/3:2', 'Auto 4:3/3:2'),
                      ('4:3', '4:3'),
                      ('16:9', '16:9'),
                      ('10:7', '10:7'),
                      ('21:9', '21:9'),
                      ('20:9', '20:9'),
                      ('19.5:9', '19.5:9'),
                      ('Stretch', _tr('Étendre', 'Stretch')),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(aspectRatio: v))),
                  ),
                  _dropdownRow<String>(
                    title: _tr('Format des cinématiques FMV', 'FMV Aspect Ratio Switch'),
                    value: _s.fmvAspectRatioSwitch,
                    items: [
                      ('Off', _tr('Désactivé', 'Off')),
                      ('Auto 4:3/3:2', 'Auto 4:3/3:2'),
                      ('4:3', '4:3'),
                      ('16:9', '16:9'),
                      ('10:7', '10:7'),
                      ('21:9', '21:9'),
                      ('20:9', '20:9'),
                      ('19.5:9', '19.5:9'),
                    ],
                    onChanged: (v) => unawaited(
                      _update(_s.copyWith(fmvAspectRatioSwitch: v)),
                    ),
                  ),
                  _dropdownRow<String>(
                    title: _tr('Rotation de l’écran', 'Display Rotation'),
                    value: _s.displayRotation,
                    items: const [
                      ('0', '0°'),
                      ('90', '90°'),
                      ('180', '180°'),
                      ('270', '270°'),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(displayRotation: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Désentrelacement', 'Deinterlacing'),
                    value: _s.deinterlaceMode,
                    items: [
                      (0, _tr('Automatique', 'Automatic')),
                      (1, _tr('Désactivé', 'Off')),
                      (2, 'Weave (TFF)'),
                      (3, 'Weave (BFF)'),
                      (4, 'Bob (TFF)'),
                      (5, 'Bob (BFF)'),
                      (6, 'Blend (TFF)'),
                      (7, 'Blend (BFF)'),
                      (8, 'Adaptive (TFF)'),
                      (9, 'Adaptive (BFF)'),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(deinterlaceMode: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Présentation bilinéaire', 'Bilinear Presentation'),
                    value: _s.linearPresentMode,
                    items: [
                      (0, _tr('Plus proche', 'Nearest')),
                      (1, _tr('Bilinéaire lisse (Défaut)', 'Bilinear Smooth')),
                      (2, _tr('Bilinéaire net', 'Bilinear Sharp')),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(linearPresentMode: v))),
                  ),
                  _switchRow(
                    title: _tr('Décalages PCRTC', 'PCRTC Offsets'),
                    value: _s.pcrtcOffsets,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(pcrtcOffsets: v))),
                  ),
                  _switchRow(
                    title: _tr('Surbalayage PCRTC', 'PCRTC Overscan'),
                    value: _s.pcrtcOverscan,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(pcrtcOverscan: v))),
                  ),
                  _switchRow(
                    title: _tr('Anti-flou PCRTC', 'PCRTC Anti-Blur'),
                    value: _s.pcrtcAntiblur,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(pcrtcAntiblur: v))),
                  ),
                  _switchRow(
                    title: _tr(
                      'Désactiver le décalage entrelacé',
                      'Disable Interlace Offset',
                    ),
                    value: _s.disableInterlaceOffset,
                    onChanged: (v) => unawaited(
                      _update(_s.copyWith(disableInterlaceOffset: v)),
                    ),
                  ),
                  _switchRow(
                    title: _tr(
                      'Désentrelacement peigne vidéo',
                      'Movie Comb Deinterlace',
                    ),
                    value: _s.movieCombDeinterlace,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(movieCombDeinterlace: v))),
                  ),
                ]),

                // 6. Shade Boost
                _sectionHeader(
                  'Shade Boost',
                  Icons.palette_outlined,
                ),
                _card([
                  _switchRow(
                    title: _tr('Activer Shade Boost', 'Enable Shade Boost'),
                    value: _s.shadeBoost,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(shadeBoost: v))),
                  ),
                  _intSliderRow(
                    title: _tr('Luminosité', 'Brightness'),
                    value: _s.shadeBoostBrightness,
                    min: 1,
                    max: 100,
                    onChanged: (v) => unawaited(
                      _update(_s.copyWith(shadeBoostBrightness: v)),
                    ),
                  ),
                  _intSliderRow(
                    title: _tr('Contraste', 'Contrast'),
                    value: _s.shadeBoostContrast,
                    min: 1,
                    max: 100,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(shadeBoostContrast: v))),
                  ),
                  _intSliderRow(
                    title: _tr('Saturation', 'Saturation'),
                    value: _s.shadeBoostSaturation,
                    min: 1,
                    max: 100,
                    onChanged: (v) => unawaited(
                      _update(_s.copyWith(shadeBoostSaturation: v)),
                    ),
                  ),
                  _intSliderRow(
                    title: 'Gamma',
                    value: _s.shadeBoostGamma,
                    min: 1,
                    max: 100,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(shadeBoostGamma: v))),
                  ),
                ]),

                // 7. Advanced Upscaling & Software Fixes
                _sectionHeader(
                  _tr('Corrections avancées & Rendu logiciel', 'Advanced Upscaling & Software Fixes'),
                  Icons.build_outlined,
                ),
                _card([
                  _dropdownRow<int>(
                    title: _tr('Décalage demi-pixel', 'Half-Pixel Offset'),
                    value: _s.halfPixelOffset,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, 'Normal (Vertex)'),
                      (2, 'Special (Texture)'),
                      (3, 'Special (Texture Agg.)'),
                      (4, 'Align to Native'),
                      (5, 'Align to Native (Vertex)'),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(halfPixelOffset: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Arrondi des sprites', 'Round Sprite'),
                    value: _s.roundSpriteOffset,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, _tr('Demi', 'Half')),
                      (2, _tr('Complet', 'Full')),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(roundSpriteOffset: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Texture dans Render Target', 'Texture Inside RT'),
                    value: _s.textureInsideRt,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, _tr('Cible interne', 'Inside Target')),
                      (2, _tr('Fusion cible', 'Merge Targets')),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(textureInsideRt: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Limiter profondeur 24 bits', 'Limit 24-Bit Depth'),
                    value: _s.limit24BitDepth,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, '24-bit'),
                      (2, '24-bit (No Z-Clear)'),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(limit24BitDepth: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Mise à l’échelle native', 'Native Scaling'),
                    value: _s.nativeScaling,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, 'Normal'),
                      (2, 'Aggressive'),
                      (3, 'Normal + Upscale'),
                      (4, 'Aggressive + Upscale'),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(nativeScaling: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Rendu CLUT CPU', 'CPU CLUT Render'),
                    value: _s.cpuClutRender,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, 'Normal'),
                      (2, 'Aggressive'),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(cpuClutRender: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Mode CLUT cible GPU', 'GPU Target CLUT Mode'),
                    value: _s.gpuTargetClutMode,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, 'Inside Target'),
                      (2, 'Full'),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(gpuTargetClutMode: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Correctif bilinéaire', 'Bilinear Upscale Hack'),
                    value: _s.bilinearHack,
                    items: [
                      (0, _tr('Automatique', 'Automatic')),
                      (1, _tr('Désactivé', 'Off')),
                      (2, _tr('Forcé', 'Forced')),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(bilinearHack: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Niveau Auto Flush', 'Auto Flush Level'),
                    value: _s.autoFlushLevel,
                    items: [
                      (0, _tr('Désactivé', 'Off')),
                      (1, _tr('Sprites uniquement', 'Sprites Only')),
                      (2, _tr('Toutes les primitives', 'All Primitives')),
                    ],
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(autoFlushLevel: v))),
                  ),
                  _intSliderRow(
                    title: _tr('Taille rendu sprites CPU', 'CPU Sprite Render Size'),
                    value: _s.cpuSpriteRenderBw,
                    min: 0,
                    max: 10,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(cpuSpriteRenderBw: v))),
                  ),
                  _dropdownRow<int>(
                    title: _tr('Niveau rendu sprites CPU', 'CPU Sprite Render Level'),
                    value: _s.cpuSpriteRenderLevel,
                    items: const [
                      (0, '0'),
                      (1, '1'),
                      (2, '2'),
                    ],
                    onChanged: (v) => unawaited(
                      _update(_s.copyWith(cpuSpriteRenderLevel: v)),
                    ),
                  ),
                  _intSliderRow(
                    title: _tr('Décalage TC X', 'TC Offset X'),
                    value: _s.tcOffsetX,
                    min: -1000,
                    max: 1000,
                    divisions: 40,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(tcOffsetX: v))),
                  ),
                  _intSliderRow(
                    title: _tr('Décalage TC Y', 'TC Offset Y'),
                    value: _s.tcOffsetY,
                    min: -1000,
                    max: 1000,
                    divisions: 40,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(tcOffsetY: v))),
                  ),
                  _intSliderRow(
                    title: _tr('SkipDraw début', 'SkipDraw Start'),
                    value: _s.skipDrawStart,
                    min: 0,
                    max: 100,
                    divisions: 100,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(skipDrawStart: v))),
                  ),
                  _intSliderRow(
                    title: _tr('SkipDraw fin', 'SkipDraw End'),
                    value: _s.skipDrawEnd,
                    min: 0,
                    max: 100,
                    divisions: 100,
                    onChanged: (v) =>
                        unawaited(_update(_s.copyWith(skipDrawEnd: v))),
                  ),
                  if (isSoftware || _s.extraThreads != 2 || !_s.autoFlushSw || !_s.swMipmap) ...[
                    _intSliderRow(
                      title: _tr('Threads rendu logiciel', 'Software Rendering Threads'),
                      value: _s.extraThreads,
                      min: 0,
                      max: 8,
                      onChanged: (v) =>
                          unawaited(_update(_s.copyWith(extraThreads: v))),
                    ),
                    _switchRow(
                      title: _tr('Auto Flush logiciel', 'Software Auto Flush'),
                      value: _s.autoFlushSw,
                      onChanged: (v) =>
                          unawaited(_update(_s.copyWith(autoFlushSw: v))),
                    ),
                    _switchRow(
                      title: _tr('Mipmapping logiciel', 'Software Mipmapping'),
                      value: _s.swMipmap,
                      onChanged: (v) =>
                          unawaited(_update(_s.copyWith(swMipmap: v))),
                    ),
                  ],
                ]),
              ],
            ),
    );
  }
}
