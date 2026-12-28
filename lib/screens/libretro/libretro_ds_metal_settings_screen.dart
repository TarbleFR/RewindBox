import 'dart:async';

import 'package:desmume_metal_internal_bridge/desmume_metal_internal_bridge.dart';
import 'package:flutter/material.dart';

import '../../l10n/metal_fx_interpolation_locale.dart';
import '../../l10n/metal_settings_locale.dart';
import '../../services/desmume_metal_internal_service.dart';
import '../../services/ui_refresh_rate_service.dart';
import 'libretro_skin_manager_screen.dart';

/// Nintendo DS Native Metal 4 Graphics, MetalFX, Frame Interpolation & Engine
/// Coexistence Settings Screen.
/// Supports French & English localization directly from the active Locale.
class LibretroDsMetalSettingsScreen extends StatefulWidget {
  const LibretroDsMetalSettingsScreen({super.key});

  @override
  State<LibretroDsMetalSettingsScreen> createState() =>
      _LibretroDsMetalSettingsScreenState();
}

class _LibretroDsMetalSettingsScreenState
    extends State<LibretroDsMetalSettingsScreen> {
  DesmumeMetalSettings _s = DesmumeMetalSettings.defaults;
  DesmumeMetalAvailability _avail = DesmumeMetalAvailability.unavailable;
  bool _supports120Hz = true;
  StreamSubscription<Map<String, dynamic>>? _sub;

  String _tr(String fr, String en) => MetalSettingsLocale.translate(context, en, fr);
  String _mfx(String key) => MetalFxInterpolationLocale.text(context, key);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _sub = DesmumeMetalInternalService.sessionEvents.listen((event) {
      if (!mounted) return;
      if (event['event'] == 'settingsChanged' ||
          event['event'] == 'sessionEnded') {
        unawaited(_load());
      }
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final s = await DesmumeMetalInternalService.loadSettings();
    final a = await DesmumeMetalInternalService.availability();
    final supports120 = await UiRefreshRateService.instance.probeSupportsProMotion120Hz();
    if (!mounted) return;
    setState(() {
      _s = s;
      _avail = a;
      _supports120Hz = supports120;
    });
  }

  Future<void> _update(DesmumeMetalSettings next) async {
    setState(() => _s = next);
    await DesmumeMetalInternalService.saveSettings(next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const scales = <int, String>{
      1: '1× (256 × 192)',
      2: '2× (512 × 384)',
      3: '3× (768 × 576)',
      4: '4× (1024 × 768)',
      5: '5× (1280 × 960)',
      6: '6× (1536 × 1152)',
      8: '8× (2048 × 1536)',
      10: '10× (2560 × 1920)',
    };
    final layoutModes = <int, String>{
      0: _tr('Auto (Portrait empilé · Paysage côte à côte)', 'Auto (Portrait Stacked · Landscape Side-by-Side)'),
      1: _tr('Empilé (Haut / Bas)', 'Stacked (Top / Bottom)'),
      2: _tr('Côte à côte (Gauche / Droite)', 'Side-by-Side (Left / Right)'),
      3: _tr('Grand écran haut + mini bas', 'Hybrid Large Top + Mini Bottom'),
      4: _tr('Écran haut seul', 'Top Screen Only'),
      5: _tr('Écran bas seul', 'Bottom Screen Only'),
      6: _tr('Mode livre gauche (90°)', 'Book Mode Left (90° CCW)'),
      7: _tr('Mode livre droite (270°)', 'Book Mode Right (90° CW)'),
    };
    final cpuModes = <int, String>{
      0: _tr('Auto (JIT AArch64 si actif, sinon Cached)', 'Auto (AArch64 JIT if ready, else Cached)'),
      1: _tr('JIT AArch64', 'AArch64 JIT'),
      2: _tr('Cached Interpreter', 'Cached Interpreter'),
      3: _tr('Interpréteur (Précision)', 'Interpreter (Accuracy)'),
    };

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _tr(
            'Nintendo DS — Moteur Metal 4 & Graphismes',
            'Nintendo DS — Metal 4 Engine & Graphics',
          ),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // 1. Engine selector: Metal 4 Native (default) vs Libretro DeSmuME (backup)
          _sectionCard(
            theme,
            _tr('Moteur Nintendo DS', 'Nintendo DS Engine'),
            [
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_tr('Moteur actif', 'Active Engine')),
                subtitle: Text(
                  _avail.available
                      ? '${_avail.metal4Supported ? 'Metal 4' : 'Metal 3'} : ${_avail.metalDevice} (ABI v${_avail.abiVersion})'
                      : _tr(
                          'DesmumeMetalCore.framework non embarqué dans cette build — bascule automatique sur DeSmuME Libretro.',
                          'DesmumeMetalCore.framework not bundled in this build — automatically falls back to DeSmuME Libretro.',
                        ),
                ),
              ),
              SegmentedButton<NdsEngineBackend>(
                segments: [
                  ButtonSegment(
                    value: NdsEngineBackend.metalNative,
                    label: Text(
                      _avail.metal4Supported
                          ? _tr('Metal 4 Natif (Défaut)', 'Metal 4 Native (Default)')
                          : _tr('Metal Natif (Défaut)', 'Metal Native (Default)'),
                    ),
                  ),
                  ButtonSegment(
                    value: NdsEngineBackend.libretro,
                    label: Text(_tr('DeSmuME Libretro (Backup)', 'DeSmuME Libretro (Backup)')),
                  ),
                ],
                selected: {_s.backend},
                onSelectionChanged: (v) => _update(_s.copyWith(backend: v.first)),
              ),
              const SizedBox(height: 10),
              Text(
                _tr(
                  'Le moteur natif Apple Metal 4 remplace DeSmuME Libretro par défaut (sans OpenGL/Vulkan). Vous pouvez repasser sur DeSmuME Libretro en secours à tout moment : les sauvegardes (.dsv), états rapides et BIOS/firmware restent entièrement partagés.',
                  'The native Apple Metal 4 engine replaces DeSmuME Libretro by default (no OpenGL/Vulkan). You can switch back to DeSmuME Libretro as a backup at any time: saves (.dsv), savestates, and BIOS/firmware stay fully shared.',
                ),
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),

          // 1b. Single Unified RewindBox Preset (black-box all-max toggle + Smooth Text)
          _sectionCard(
            theme,
            _tr('RewindBox Préréglages', 'RewindBox Presets'),
            [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _tr('RewindBox Préréglages', 'RewindBox Presets'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  _s.rewindBoxPresetEnabled
                      ? _tr(
                          'Activé — Pousse automatiquement le rendu au maximum.',
                          'On — Automatically pushes visuals to the maximum.',
                        )
                      : _tr(
                          'Désactivé — Rendu Nintendo DS d’origine.',
                          'Off — Original Nintendo DS rendering.',
                        ),
                ),
                value: _s.rewindBoxPresetEnabled,
                onChanged: (v) => _update(_s.withRewindBoxPreset(v)),
              ),
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  _tr(
                    'Pousse automatiquement le rendu Nintendo DS au maximum en un seul bouton : ombres et éclairages plus réalistes sur les personnages et décors, textures plus fines, contours adoucis et écriture plus fluide.',
                    'Automatically pushes Nintendo DS visuals to the maximum in one toggle: more realistic shadows and lighting on characters and environments, sharper textures, smoother edges, and cleaner text.',
                  ),
                  style: theme.textTheme.bodySmall,
                ),
              ),
            ],
          ),

          // 1c. Per-game & default Lighting settings panel
          _sectionCard(
            theme,
            _tr('Éclairage', 'Lighting'),
            [
              Text(
                _tr('Occlusion ambiante', 'Ambient occlusion'),
                style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              SegmentedButton<int>(
                segments: [
                  ButtonSegment(
                    value: 0,
                    label: Text(_tr('Désactivé', 'Off')),
                  ),
                  const ButtonSegment(
                    value: 1,
                    label: Text('SSAO'),
                  ),
                  const ButtonSegment(
                    value: 2,
                    label: Text('MXAO'),
                  ),
                ],
                selected: {_s.lighting.aoMode.clamp(0, 2)},
                onSelectionChanged: (v) {
                  final nextL = _s.lighting.copyWith(aoMode: v.first);
                  _update(_s.copyWith(
                    lighting: nextL,
                    shadowMode: nextL.anyEnabled ? 2 : 0,
                  ));
                },
              ),
              const SizedBox(height: 12),
              Opacity(
                opacity: _s.lighting.aoMode > 0 ? 1.0 : 0.42,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _tr('Distance d’occlusion', 'Occlusion distance'),
                      style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    Row(
                      children: [
                        SizedBox(
                          width: 36,
                          child: Text(
                            _s.lighting.aoDistance.toStringAsFixed(1),
                            style: theme.textTheme.bodyMedium,
                          ),
                        ),
                        Expanded(
                          child: Slider(
                            value: _s.lighting.aoDistance.clamp(0.4, 3.0),
                            min: 0.4,
                            max: 3.0,
                            divisions: 26,
                            onChanged: _s.lighting.aoMode > 0
                                ? (v) => _update(_s.copyWith(
                                      lighting: _s.lighting.copyWith(aoDistance: v),
                                    ))
                                : null,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const Divider(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _tr('Modèles lissés', 'Smoothed models'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  _tr('Versions plus lisses des modèles du jeu', 'Smoother versions of game models'),
                ),
                value: _s.lighting.smoothedModels,
                onChanged: (v) {
                  final nextL = _s.lighting.copyWith(smoothedModels: v);
                  _update(_s.copyWith(
                    lighting: nextL,
                    shadowMode: nextL.anyEnabled ? 2 : 0,
                  ));
                },
              ),
              const Divider(height: 1),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _tr('Modèles en volume', 'Billboard models'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  _tr('Donne du relief aux éléments plats en 3D', 'Replace flat pictures with 3D models'),
                ),
                value: _s.lighting.billboardModels,
                onChanged: (v) {
                  final nextL = _s.lighting.copyWith(billboardModels: v);
                  _update(_s.copyWith(
                    lighting: nextL,
                    shadowMode: nextL.anyEnabled ? 2 : 0,
                  ));
                },
              ),
              const Divider(height: 1),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _tr('Ombres solaires', 'Sun shadows'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  _tr('Ombres projetées par le soleil', 'Shadows cast by the sun'),
                ),
                value: _s.lighting.sunShadows,
                onChanged: (v) {
                  final nextL = _s.lighting.copyWith(sunShadows: v);
                  _update(_s.copyWith(
                    lighting: nextL,
                    shadowMode: nextL.anyEnabled ? 2 : 0,
                  ));
                },
              ),
              const Divider(height: 1),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _tr('Lumière de contour', 'Rim light'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  _tr('Éclairage subtil le long des bords des objets', 'Light along the edges of objects'),
                ),
                value: _s.lighting.rimLight,
                onChanged: (v) {
                  final nextL = _s.lighting.copyWith(rimLight: v);
                  _update(_s.copyWith(
                    lighting: nextL,
                    shadowMode: nextL.anyEnabled ? 2 : 0,
                  ));
                },
              ),
              const SizedBox(height: 4),
              Text(
                _tr(
                  'Réglages par défaut. Chaque jeu peut être ajusté en direct depuis le menu pause en jeu.',
                  'Default settings. Each game can be tuned live from the in-game pause menu.',
                ),
                style: theme.textTheme.bodySmall,
              ),
              if (_s.gameLightingOverrides.isNotEmpty)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: () => _update(_s.copyWith(
                      gameLightingOverrides: const <String, DesmumeMetalLightingSettings>{},
                    )),
                    child: Text(
                      _tr('Réinitialiser les réglages par jeu', 'Reset per-game lighting overrides'),
                    ),
                  ),
                ),
            ],
          ),

          // 2. MetalFX & Metal Frame Interpolation (requested graphics options)
          _sectionCard(
            theme,
            _mfx('dsSectionTitle'),
            [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_mfx('dsMetalFxTitle')),
                subtitle: Text(
                  _avail.metalfxSpatialSupported
                      ? _mfx('dsMetalFxSubtitle')
                      : _mfx('dsMetalFxUnavailable'),
                ),
                value: _s.metalfxSpatial,
                onChanged: _avail.metalfxSpatialSupported
                    ? (v) => _update(_s.copyWith(metalfxSpatial: v))
                    : null,
              ),
              const Divider(),
              DropdownButtonFormField<int>(
                key: ValueKey('fi_${_s.frameInterpMode}'),
                initialValue: _s.frameInterpMode,
                decoration: InputDecoration(
                  labelText: _mfx('dsFiLabel'),
                ),
                items: [
                  DropdownMenuItem(
                    value: 0,
                    child: Text(_mfx('dsFiOff')),
                  ),
                  DropdownMenuItem(
                    value: 1,
                    child: Text(
                      _avail.metalfxFiSupported
                          ? _mfx('dsFiOn')
                          : _mfx('dsFiUnavailable'),
                    ),
                  ),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(frameInterpMode: v));
                },
              ),
              if (_s.frameInterpMode == 1) ...[
                const SizedBox(height: 8),
                DropdownButtonFormField<int>(
                  key: ValueKey('fi_hz_${_supports120Hz ? _s.frameInterpTargetHz : 60}_${_supports120Hz}'),
                  initialValue: (_supports120Hz && _s.frameInterpTargetHz >= 100) ? 120 : 60,
                  decoration: InputDecoration(
                    labelText: _mfx('dsFiTargetHzLabel'),
                  ),
                  items: [
                    DropdownMenuItem(
                      value: 120,
                      enabled: _supports120Hz,
                      child: Text(
                        _supports120Hz
                            ? _mfx('dsFi120Hz')
                            : '${_mfx('dsFi120Hz')} — ${_mfx('proMotionUnsupportedPhone')}',
                        style: _supports120Hz
                            ? null
                            : TextStyle(color: theme.disabledColor),
                      ),
                    ),
                    DropdownMenuItem(
                      value: 60,
                      child: Text(_mfx('dsFi60Hz')),
                    ),
                  ],
                  onChanged: (v) {
                    if (v == null || (v >= 100 && !_supports120Hz)) return;
                    _update(_s.copyWith(frameInterpTargetHz: v));
                  },
                ),
              ],
              const SizedBox(height: 6),
              Text(
                _mfx('dsFiFooter'),
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),

          // 3. 3D Rendering & Resolution
          _sectionCard(
            theme,
            _avail.metal4Supported
                ? _tr('Rendu 3D Metal 4 & Résolution', 'Metal 4 3D Rendering & Resolution')
                : _tr('Rendu 3D Metal & Résolution', 'Metal 3D Rendering & Resolution'),
            [
              DropdownButtonFormField<int>(
                key: ValueKey('scale_${_s.resolutionScale}'),
                initialValue: scales.containsKey(_s.resolutionScale) ? _s.resolutionScale : 4,
                decoration: InputDecoration(
                  labelText: _tr('Résolution interne 3D', 'Internal 3D Resolution'),
                ),
                items: [
                  for (final e in scales.entries)
                    DropdownMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(resolutionScale: v));
                },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('rend_${_s.rendererMode}'),
                initialValue: _s.rendererMode,
                decoration: InputDecoration(
                  labelText: _tr('Moteur de rendu 3D', '3D Renderer'),
                ),
                items: [
                  DropdownMenuItem(
                    value: 0,
                    child: Text(_tr('Metal 4 Matériel (Recommandé)', 'Metal 4 Hardware (Recommended)')),
                  ),
                  DropdownMenuItem(
                    value: 1,
                    child: Text(_tr('Logiciel (Référence exacte)', 'Software (Exact Reference)')),
                  ),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(rendererMode: v));
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_tr('Afficher le HUD FPS natif / présenté', 'Show Native / Presented FPS HUD')),
                value: _s.showHud,
                onChanged: (v) => _update(_s.copyWith(showHud: v)),
              ),
            ],
          ),

          // 4. Dual-Screen Layout
          _sectionCard(
            theme,
            _tr('Écrans Nintendo DS', 'Nintendo DS Screens'),
            [
              DropdownButtonFormField<int>(
                key: ValueKey('layout_${_s.layoutMode}'),
                initialValue: layoutModes.containsKey(_s.layoutMode) ? _s.layoutMode : 0,
                decoration: InputDecoration(
                  labelText: _tr('Disposition des écrans', 'Screen Layout'),
                ),
                items: [
                  for (final e in layoutModes.entries)
                    DropdownMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(layoutMode: v));
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_tr('Inverser les écrans Haut / Bas', 'Swap Top / Bottom Screens')),
                value: _s.swapScreens,
                onChanged: (v) => _update(_s.copyWith(swapScreens: v)),
              ),
              _sliderRow(
                _tr('Espace entre les écrans (px)', 'Screen Gap (px)'),
                _s.screenGap.toDouble(),
                0.0,
                64.0,
                (v) => _update(_s.copyWith(screenGap: v.round())),
                digits: 0,
              ),
            ],
          ),

          // 5. Color Grading
          _sectionCard(
            theme,
            _tr('Étalonnage couleur', 'Color Grading'),
            [
              _sliderRow(_tr('Saturation', 'Saturation'), _s.saturation, 0.0, 2.0,
                  (v) => _update(_s.copyWith(saturation: v))),
              _sliderRow(_tr('Luminosité', 'Brightness'), _s.brightness, -0.5, 0.5,
                  (v) => _update(_s.copyWith(brightness: v))),
              _sliderRow(_tr('Contraste', 'Contrast'), _s.contrast, 0.5, 2.0,
                  (v) => _update(_s.copyWith(contrast: v))),
              _sliderRow('Gamma', _s.gamma, 0.5, 2.5,
                  (v) => _update(_s.copyWith(gamma: v))),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => _update(_s.copyWith(
                    saturation: 1.0,
                    brightness: 0.0,
                    contrast: 1.0,
                    gamma: 1.0,
                  )),
                  child: Text(_tr('Réinitialiser les couleurs', 'Reset Colors')),
                ),
              ),
            ],
          ),

          // 6. Unified Catalogues & Customisation (Skins + Cheats)
          _sectionCard(
            theme,
            _tr('Catalogues unifiés Nintendo DS', 'Nintendo DS Unified Catalogues'),
            [
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.palette_outlined),
                title: Text(_tr('Skins de manette Nintendo DS', 'Nintendo DS Controller Skins')),
                subtitle: Text(
                  _tr(
                    'Catalogue unifié (.deltaskin / .manicskin), sélection portrait/paysage partagée avec le menu en jeu.',
                    'Unified catalogue (.deltaskin / .manicskin), portrait/landscape selection shared with the in-game menu.',
                  ),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push<void>(
                  MaterialPageRoute<void>(
                    builder: (_) => const LibretroSkinManagerScreen(console: 'nds'),
                  ),
                ),
              ),
              const Divider(),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.bolt_outlined),
                title: Text(_tr('Codes de triche (Catalogue unifié)', 'Cheats (Unified Catalogue)')),
                subtitle: Text(
                  _tr(
                    'Accessible directement dans le menu pause en jeu : catalogue Action Replay DS unifié, saisie manuelle et import .cht.',
                    'Available directly in the in-game pause menu: unified DS Action Replay catalogue, manual entry, and .cht import.',
                  ),
                ),
              ),
            ],
          ),

          // 7. CPU, BIOS & Controls Info
          _sectionCard(
            theme,
            _tr('CPU, BIOS & Contrôles', 'CPU, BIOS & Controls'),
            [
              DropdownButtonFormField<int>(
                key: ValueKey('cpu_${_s.cpuMode}'),
                initialValue: cpuModes.containsKey(_s.cpuMode) ? _s.cpuMode : 0,
                decoration: InputDecoration(
                  labelText: _tr('Mode CPU ARM9/ARM7', 'ARM9/ARM7 CPU Mode'),
                ),
                items: [
                  for (final e in cpuModes.entries)
                    DropdownMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(cpuMode: v));
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_tr('Utiliser les BIOS externes DS (bios7.bin / bios9.bin / firmware.bin)', 'Use External DS BIOS (bios7.bin / bios9.bin / firmware.bin)')),
                subtitle: Text(_tr('Stockés dans Documents/Libretro/System', 'Stored in Documents/Libretro/System')),
                value: _s.useExternalBios,
                onChanged: (v) => _update(_s.copyWith(useExternalBios: v)),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('mic_${_s.micMode}'),
                initialValue: _s.micMode.clamp(0, 1),
                decoration: InputDecoration(
                  labelText: _tr('Micro Nintendo DS', 'Nintendo DS Microphone'),
                ),
                items: [
                  DropdownMenuItem(
                    value: 0,
                    child: Text(_tr('Bruit simulé (bouton L2 / menu)', 'Simulated Noise (L2 / menu button)')),
                  ),
                  DropdownMenuItem(
                    value: 1,
                    child: Text(_tr('Micro iPhone réel (souffle / voix)', 'Real iPhone Microphone (blow / voice)')),
                  ),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(micMode: v));
                },
              ),
              const Divider(),
              Text(
                _tr(
                  'Manette : le stick analogique gauche contrôle également la croix directionnelle par défaut sur tous les jeux DS, tout en gardant la croix directionnelle active.',
                  'Controller: the left analog stick also controls the D-pad by default across all DS games while keeping the physical D-pad active.',
                ),
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _sectionCard(ThemeData theme, String title, List<Widget> children) {
    return Card(
      margin: const EdgeInsets.only(bottom: 14),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              title,
              style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 10),
            ...children,
          ],
        ),
      ),
    );
  }

  Widget _sliderRow(
    String label,
    double value,
    double min,
    double max,
    ValueChanged<double> onChanged, {
    int digits = 2,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label),
            Text(value.toStringAsFixed(digits)),
          ],
        ),
        Slider(
          value: value.clamp(min, max),
          min: min,
          max: max,
          onChanged: onChanged,
        ),
      ],
    );
  }
}
