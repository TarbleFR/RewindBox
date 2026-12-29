import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mupen_metal_internal_bridge/mupen_metal_internal_bridge.dart';

import '../../l10n/metal_fx_interpolation_locale.dart';
import '../../l10n/metal_settings_locale.dart';
import '../../services/mupen_metal_internal_service.dart';
import '../../services/ui_refresh_rate_service.dart';
import 'libretro_skin_manager_screen.dart';

/// Nintendo 64 Native Metal 4 Graphics, GLideN64, MetalFX, Frame Interpolation
/// & Backup Engine Coexistence Settings Screen.
class LibretroN64MetalSettingsScreen extends StatefulWidget {
  const LibretroN64MetalSettingsScreen({super.key});

  @override
  State<LibretroN64MetalSettingsScreen> createState() =>
      _LibretroN64MetalSettingsScreenState();
}

class _LibretroN64MetalSettingsScreenState
    extends State<LibretroN64MetalSettingsScreen>
    with LibretroPageNavigation<LibretroN64MetalSettingsScreen> {
  MupenMetalSettings _s = MupenMetalSettings.defaults;
  MupenMetalAvailability _avail = MupenMetalAvailability.unavailable;
  bool _availLoaded = false;
  bool _supports120Hz = true;
  StreamSubscription<Map<String, dynamic>>? _sub;

  String _tr(String fr, String en) =>
      MetalSettingsLocale.translate(context, en, fr);
  String _mfx(String key) => MetalFxInterpolationLocale.text(context, key);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _sub = MupenMetalInternalService.sessionEvents.listen((event) {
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
    final s = await MupenMetalInternalService.loadSettings();
    final a = await MupenMetalInternalService.availability();
    final supports120 = await UiRefreshRateService.instance
        .probeSupportsProMotion120Hz();
    if (!mounted) return;
    setState(() {
      _s = s;
      _avail = a;
      _availLoaded = true;
      _supports120Hz = supports120;
    });
  }

  Future<void> _update(MupenMetalSettings next) async {
    setState(() => _s = next);
    await MupenMetalInternalService.saveSettings(next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const scales = <int, String>{
      1: '1× (320 × 240)',
      2: '2× (640 × 480)',
      3: '3× (960 × 720)',
      4: '4× (1280 × 960)',
      6: '6× (1920 × 1440)',
      8: '8× (2560 × 1920)',
      10: '10× (3200 × 2400)',
      12: '12× (3840 × 2880)',
    };
    final aspectModes = <int, String>{
      0: _tr('4:3 Classique', '4:3 Classic'),
      1: _tr('16:9 Large ajusté', '16:9 Widescreen Adjusted'),
      2: _tr('16:9 Étiré', '16:9 Stretched'),
      3: _tr('Plein écran', 'Full Screen'),
      4: _tr('Échelle entière', 'Integer Scale'),
    };
    final postFilters = <int, String>{
      0: _tr('Aucun', 'None'),
      1: _tr('Bilinéaire', 'Bilinear'),
      2: _tr('Netteté CAS', 'CAS Sharpening'),
      3: _tr('CRT Rétro', 'Retro CRT'),
      4: 'FXAA',
      5: 'Anime4K',
    };
    final cpuModes = <int, String>{
      0: _tr(
        'Auto (JIT AArch64 si actif, sinon Cached)',
        'Auto (AArch64 JIT if ready, else Cached)',
      ),
      1: _tr('JIT AArch64 (Dynarec)', 'AArch64 JIT (Dynarec)'),
      2: _tr('Cached Interpreter', 'Cached Interpreter'),
      3: _tr('Pure Interpreter (Précision)', 'Pure Interpreter (Accuracy)'),
    };
    final rspModes = <int, String>{
      0: _tr('HLE (Rapide · Recommandé)', 'HLE (Fast · Recommended)'),
      1: _tr('CXD4 LLE (Haute précision)', 'CXD4 LLE (High Accuracy)'),
    };
    final pakTypes = <int, String>{
      0: _tr('Aucun', 'None'),
      1: 'Controller Pak (MemPak)',
      2: 'Rumble Pak',
    };

    final canSelectMetal = !_availLoaded || _avail.available;

    return libretroPage(
      Scaffold(
        appBar: libretroPageAppBar(
          context,
          _tr(
            'Nintendo 64 — Moteur Metal 4 & Graphismes',
            'Nintendo 64 — Metal 4 Engine & Graphics',
          ),
        ),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // 1. Engine selector: Libretro Mupen64Plus-Next (default) vs Metal 4 Native (second choice)
            _sectionCard(theme, _tr('Moteur Nintendo 64', 'Nintendo 64 Engine'), [
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_tr('Moteur actif', 'Active Engine')),
                subtitle: Text(
                  !_availLoaded
                      ? _tr(
                          'Vérification du moteur Metal 4…',
                          'Checking Metal 4 engine availability…',
                        )
                      : _avail.available
                      ? '${_avail.metal4Supported ? 'Metal 4' : 'Metal 3'} : ${_avail.metalDevice} (ABI v${_avail.abiVersion})'
                      : _tr(
                          'MupenMetalCore.framework non embarqué dans cette build — Mupen64Plus-Next Libretro reste utilisé.',
                          'MupenMetalCore.framework not bundled in this build — Mupen64Plus-Next Libretro remains active.',
                        ),
                ),
              ),
              _engineOptionRow(
                theme,
                key: const ValueKey('n64-engine-libretro'),
                selected: _s.backend == N64EngineBackend.libretro,
                title: _tr(
                  'Mupen64Plus-Next Libretro (Défaut)',
                  'Mupen64Plus-Next Libretro (Default)',
                ),
                subtitle: _tr(
                  'Moteur Nintendo 64 stable par défaut (JIT + présentateur Metal 4).',
                  'Default stable Nintendo 64 engine (JIT + Metal 4 presenter).',
                ),
                onTap: () =>
                    _update(_s.copyWith(backend: N64EngineBackend.libretro)),
              ),
              const SizedBox(height: 6),
              _engineOptionRow(
                theme,
                key: const ValueKey('n64-engine-metal4'),
                selected: _s.backend == N64EngineBackend.metalNative,
                enabled: canSelectMetal,
                title: _avail.metal4Supported || !_availLoaded
                    ? _tr(
                        'Mupen64Plus Metal 4 Natif (Second choix)',
                        'Mupen64Plus Metal 4 Native (Second choice)',
                      )
                    : _tr(
                        'Mupen64Plus Metal Natif (Second choix)',
                        'Mupen64Plus Metal Native (Second choice)',
                      ),
                subtitle: _tr(
                  'Moteur autonome GLideN64 Metal 4 en mise au point — sauvegardes (.srm) partagées.',
                  'Standalone GLideN64 Metal 4 engine under development — shared (.srm) saves.',
                ),
                onTap: canSelectMetal
                    ? () => _update(
                        _s.copyWith(backend: N64EngineBackend.metalNative),
                      )
                    : null,
              ),
              const SizedBox(height: 10),
              Text(
                _tr(
                  'Mupen64Plus-Next Libretro est le moteur Nintendo 64 par défaut. Le moteur natif Apple Metal 4 (GLideN64 Metal 4, sans OpenGL ES ni Vulkan) reste sélectionnable en second choix pendant sa mise au point : les sauvegardes (.srm) restent partagées.',
                  'Mupen64Plus-Next Libretro is the default Nintendo 64 engine. The native Apple Metal 4 engine (GLideN64 Metal 4, zero OpenGL ES or Vulkan) remains selectable as a second choice while under development: saves (.srm) remain shared.',
                ),
                style: theme.textTheme.bodySmall,
              ),
            ]),

          // 2. MetalFX & Frame Interpolation
          _sectionCard(theme, _mfx('dsSectionTitle'), [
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
              key: ValueKey('n64_fi_${_s.frameInterpMode}'),
              initialValue: _s.frameInterpMode,
              decoration: InputDecoration(labelText: _mfx('dsFiLabel')),
              items: [
                DropdownMenuItem(value: 0, child: Text(_mfx('dsFiOff'))),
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
                key: ValueKey(
                  'n64_fi_hz_${_supports120Hz ? _s.frameInterpTargetHz : 60}_$_supports120Hz',
                ),
                initialValue: (_supports120Hz && _s.frameInterpTargetHz >= 100)
                    ? 120
                    : 60,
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
                  DropdownMenuItem(value: 60, child: Text(_mfx('dsFi60Hz'))),
                ],
                onChanged: (v) {
                  if (v == null || (v >= 100 && !_supports120Hz)) return;
                  _update(_s.copyWith(frameInterpTargetHz: v));
                },
              ),
            ],
            const SizedBox(height: 6),
            Text(_mfx('dsFiFooter'), style: theme.textTheme.bodySmall),
          ]),

          // 3. GLideN64 Metal 4 Rendering & Resolution
          _sectionCard(
            theme,
            _avail.metal4Supported
                ? _tr(
                    'Rendu 3D Metal 4 & Résolution',
                    'Metal 4 3D Rendering & Resolution',
                  )
                : _tr(
                    'Rendu 3D Metal & Résolution',
                    'Metal 3D Rendering & Resolution',
                  ),
            [
              DropdownButtonFormField<int>(
                key: ValueKey('n64_scale_${_s.resolutionScale}'),
                initialValue: scales.containsKey(_s.resolutionScale)
                    ? _s.resolutionScale
                    : 4,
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
                key: ValueKey('n64_aspect_${_s.aspectMode}'),
                initialValue: aspectModes.containsKey(_s.aspectMode)
                    ? _s.aspectMode
                    : 0,
                decoration: InputDecoration(
                  labelText: _tr('Format d’image', 'Aspect Ratio'),
                ),
                items: [
                  for (final e in aspectModes.entries)
                    DropdownMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(aspectMode: v));
                },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('n64_msaa_${_s.msaaSamples}'),
                initialValue: _s.msaaSamples,
                decoration: InputDecoration(
                  labelText: _tr('Anticrénelage (MSAA)', 'Anti-Aliasing (MSAA)'),
                ),
                items: [
                  DropdownMenuItem(
                    value: 0,
                    child: Text(_tr('Désactivé', 'Off')),
                  ),
                  const DropdownMenuItem(value: 2, child: Text('2× MSAA')),
                  const DropdownMenuItem(value: 4, child: Text('4× MSAA')),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(msaaSamples: v));
                },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('n64_bilin_${_s.bilinearMode}'),
                initialValue: _s.bilinearMode,
                decoration: InputDecoration(
                  labelText: _tr('Filtrage des textures', 'Texture Filtering'),
                ),
                items: [
                  DropdownMenuItem(
                    value: 1,
                    child: Text(
                      _tr('Bilinéaire standard', 'Standard Bilinear'),
                    ),
                  ),
                  DropdownMenuItem(
                    value: 0,
                    child: Text(_tr('N64 3-Point', 'N64 3-Point')),
                  ),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(bilinearMode: v));
                },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('n64_post_${_s.postFilter}'),
                initialValue: postFilters.containsKey(_s.postFilter)
                    ? _s.postFilter
                    : 0,
                decoration: InputDecoration(
                  labelText: _tr('Filtre post-traitement', 'Post-Processing Filter'),
                ),
                items: [
                  for (final e in postFilters.entries)
                    DropdownMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(postFilter: v));
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _tr(
                    'Émulation Framebuffer (effets 2D/3D fidèles)',
                    'Framebuffer Emulation (accurate 2D/3D effects)',
                  ),
                ),
                value: _s.fbEmulation,
                onChanged: (v) => _update(_s.copyWith(fbEmulation: v)),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _tr('Filtre de textures hybride', 'Hybrid Texture Filter'),
                ),
                value: _s.hybridFilter,
                onChanged: (v) => _update(_s.copyWith(hybridFilter: v)),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_tr('Tramage N64 (Dithering)', 'N64 Dithering')),
                value: _s.ditheringPattern,
                onChanged: (v) => _update(_s.copyWith(ditheringPattern: v)),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_tr('Émulation LOD', 'LOD Emulation')),
                value: _s.lodEmulation,
                onChanged: (v) => _update(_s.copyWith(lodEmulation: v)),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _tr(
                    'Afficher le HUD FPS natif / présenté',
                    'Show Native / Presented FPS HUD',
                  ),
                ),
                value: _s.showHud,
                onChanged: (v) => _update(_s.copyWith(showHud: v)),
              ),
            ],
          ),

          // 4. Color Grading
          _sectionCard(theme, _tr('Étalonnage couleur', 'Color Grading'), [
            _sliderRow(
              _tr('Saturation', 'Saturation'),
              _s.saturation,
              0.0,
              2.0,
              (v) => _update(_s.copyWith(saturation: v)),
            ),
            _sliderRow(
              _tr('Luminosité', 'Brightness'),
              _s.brightness,
              -0.5,
              0.5,
              (v) => _update(_s.copyWith(brightness: v)),
            ),
            _sliderRow(
              _tr('Contraste', 'Contrast'),
              _s.contrast,
              0.5,
              2.0,
              (v) => _update(_s.copyWith(contrast: v)),
            ),
            _sliderRow(
              'Gamma',
              _s.gamma,
              0.5,
              2.5,
              (v) => _update(_s.copyWith(gamma: v)),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => _update(
                  _s.copyWith(
                    saturation: 1.0,
                    brightness: 0.0,
                    contrast: 1.0,
                    gamma: 1.0,
                  ),
                ),
                child: Text(_tr('Réinitialiser les couleurs', 'Reset Colors')),
              ),
            ),
          ]),

          // 5. CPU, RSP & Expansion Pak
          _sectionCard(
            theme,
            _tr('CPU, RSP & Accessoires N64', 'CPU, RSP & N64 Accessories'),
            [
              DropdownButtonFormField<int>(
                key: ValueKey('n64_cpu_${_s.cpuMode}'),
                initialValue: cpuModes.containsKey(_s.cpuMode) ? _s.cpuMode : 0,
                decoration: InputDecoration(
                  labelText: _tr('Mode CPU R4300i', 'R4300i CPU Mode'),
                ),
                items: [
                  for (final e in cpuModes.entries)
                    DropdownMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(cpuMode: v));
                },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('n64_rsp_${_s.rspMode}'),
                initialValue: rspModes.containsKey(_s.rspMode) ? _s.rspMode : 0,
                decoration: InputDecoration(
                  labelText: _tr('Plugin RSP', 'RSP Plugin'),
                ),
                items: [
                  for (final e in rspModes.entries)
                    DropdownMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(rspMode: v));
                },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('n64_pak1_${_s.pak1Type}'),
                initialValue: pakTypes.containsKey(_s.pak1Type)
                    ? _s.pak1Type
                    : 1,
                decoration: InputDecoration(
                  labelText: _tr('Accessoire Port 1', 'Port 1 Pak'),
                ),
                items: [
                  for (final e in pakTypes.entries)
                    DropdownMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: (v) {
                  if (v != null) _update(_s.copyWith(pak1Type: v));
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _tr('Expansion Pak (8 Mio RDRAM)', 'Expansion Pak (8 MiB RDRAM)'),
                ),
                value: _s.expansionPak,
                onChanged: (v) => _update(_s.copyWith(expansionPak: v)),
              ),
              const Divider(),
              LibretroFocusRing(
                radius: 12,
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.palette_outlined),
                  title: Text(
                    _tr(
                      'Skins de manette Nintendo 64',
                      'Nintendo 64 Controller Skins',
                    ),
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push<void>(
                    MaterialPageRoute<void>(
                      builder: (_) =>
                          const LibretroSkinManagerScreen(console: 'n64'),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    ),
    );
  }

  Widget _engineOptionRow(
    ThemeData theme, {
    required Key key,
    required bool selected,
    required String title,
    required String subtitle,
    bool enabled = true,
    VoidCallback? onTap,
  }) {
    final radius = BorderRadius.circular(12);
    return LibretroFocusRing(
      radius: 14,
      child: Material(
        color: selected
            ? theme.colorScheme.primaryContainer.withValues(alpha: 0.45)
            : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: radius,
        child: ListTile(
          key: key,
          shape: RoundedRectangleBorder(borderRadius: radius),
          enabled: enabled,
          selected: selected,
          leading: Icon(
            selected
                ? Icons.radio_button_checked
                : Icons.radio_button_unchecked,
            color: selected
                ? theme.colorScheme.primary
                : theme.colorScheme.onSurfaceVariant,
          ),
          title: Text(title),
          subtitle: Text(subtitle),
          onTap: enabled ? onTap : null,
        ),
      ),
    );
  }

  Widget _sectionCard(ThemeData theme, String title, List<Widget> children) {
    return Card(
      margin: const EdgeInsets.only(bottom: 14),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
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
    return Row(
      children: [
        Expanded(flex: 3, child: Text(label)),
        Expanded(
          flex: 5,
          child: Slider(value: value.clamp(min, max), min: min, max: max, onChanged: onChanged),
        ),
        SizedBox(
          width: 48,
          child: Text(
            value.toStringAsFixed(digits),
            textAlign: TextAlign.right,
          ),
        ),
      ],
    );
  }
}
