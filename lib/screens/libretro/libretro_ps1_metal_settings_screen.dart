import 'dart:async';
import 'dart:io';

import 'package:beetle_metal_internal_bridge/beetle_metal_internal_bridge.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../l10n/metal_fx_interpolation_locale.dart';
import '../../l10n/metal_settings_locale.dart';
import '../../l10n/texture_catalog_locale.dart';
import '../../services/beetle_metal_internal_service.dart';
import '../../services/libretro_internal_service.dart';
import '../../services/texture_catalog_service.dart';
import '../../services/ui_refresh_rate_service.dart';
import '../enhancements/enhancements_catalog_screen.dart';
import 'libretro_bios_checker_screen.dart';
import 'libretro_resolution_screen.dart';
import 'libretro_skin_manager_screen.dart';

/// PlayStation 1 Native Metal 4 Settings & Offline Upscale Studio Screen.
/// Supports English & French localization directly from the active Locale.
class LibretroPs1MetalSettingsScreen extends StatefulWidget {
  const LibretroPs1MetalSettingsScreen({super.key});

  @override
  State<LibretroPs1MetalSettingsScreen> createState() =>
      _LibretroPs1MetalSettingsScreenState();
}

class _LibretroPs1MetalSettingsScreenState
    extends State<LibretroPs1MetalSettingsScreen> {
  BeetleMetalSettings _s = BeetleMetalSettings.defaults;
  BeetleMetalAvailability _avail = BeetleMetalAvailability.unavailable;
  bool _supports120Hz = true;
  Map<String, Map<String, int>> _gameCtrlOverrides = const <String, Map<String, int>>{};
  Map<String, dynamic> _studioScan = const <String, dynamic>{};
  String? _selectedModelPath;
  String _upscaleBackend = 'metalfx';
  int _upscaleScale = 2;
  String? _previewBefore;
  String? _previewAfter;
  String _studioStatus = '';
  bool _batchRunning = false;
  double _batchProgress = 0.0;
  StreamSubscription<Map<String, dynamic>>? _sub;

  String _tr(String fr, String en) => MetalSettingsLocale.translate(context, en, fr);
  String _mfx(String key) => MetalFxInterpolationLocale.text(context, key);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _sub = BeetleMetalInternalService.sessionEvents.listen((event) {
      if (!mounted) return;
      if (event['event'] == 'upscaleProgress') {
        final done = (event['done'] as num?)?.toInt() ?? 0;
        final total = (event['total'] as num?)?.toInt() ?? 1;
        setState(() {
          _batchProgress = total > 0 ? done / total : 0.0;
          _studioStatus = '$done / $total (${event['currentFile'] ?? ''})';
        });
      } else if (event['event'] == 'graphicsConfigChanged' ||
          event['event'] == 'controllerConfigChanged' ||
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
    final s = await BeetleMetalInternalService.loadSettings();
    final a = await BeetleMetalInternalService.availability();
    final supports120 = await UiRefreshRateService.instance.probeSupportsProMotion120Hz();
    final ctrlOverrides = await BeetleMetalInternalService.loadAllGameControllerOverrides();
    final saves = await LibretroInternalService.savesDirectory();
    final models = await BeetleMetalInternalService.modelsDirectory();
    final scan = await BeetleMetalInternalBridge.upscaleStudioScan(
      savesDir: saves.path,
      modelsDir: models.path,
    );
    if (!mounted) return;
    setState(() {
      _s = s;
      _avail = a;
      _supports120Hz = supports120;
      _gameCtrlOverrides = ctrlOverrides;
      _studioScan = scan;
      _batchRunning = scan['batchRunning'] == true;
    });
  }

  Future<void> _update(BeetleMetalSettings next) async {
    setState(() => _s = next);
    await BeetleMetalInternalService.saveSettings(next);
  }

  Future<void> _openHdTextureCatalog() async {
    final opened = await TextureCatalogService.openConsole('ps1', consoleKey: 'psx');
    if (!opened && mounted) {
      final msg = TextureCatalogLocale.text(Localizations.localeOf(context), 'openFailed');
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  Future<void> _importCoreMlModel() async {
    final picked = await FilePicker.pickFiles(type: FileType.any, allowMultiple: false);
    final srcPath = picked?.files.firstOrNull?.path;
    if (srcPath == null || !mounted) return;
    final models = await BeetleMetalInternalService.modelsDirectory();
    final res = await BeetleMetalInternalBridge.upscaleStudioImportModel(
      sourcePath: srcPath,
      modelsDir: models.path,
    );
    if (!mounted) return;
    if (res['success'] == true) {
      setState(() {
        _selectedModelPath = res['path']?.toString();
        _upscaleBackend = 'coreml';
        _studioStatus = MetalSettingsLocale.format(
          context,
          'Imported Core ML model: {name}',
          'Modèle Core ML importé : {name}',
          <String, Object?>{'name': res['name']},
        );
      });
      await _load();
    } else {
      setState(() {
        _studioStatus = res['error']?.toString() ?? _tr('Échec de l’import Core ML.', 'Core ML import failed.');
      });
    }
  }

  Future<void> _previewFolder(Map<String, dynamic> folder) async {
    final sample = folder['sampleTexture']?.toString() ?? '';
    if (sample.isEmpty) return;
    final tmp = await getTemporaryDirectory();
    final res = await BeetleMetalInternalBridge.upscaleStudioPreview(
      inputPngPath: sample,
      backend: _upscaleBackend,
      modelPath: _upscaleBackend == 'coreml' ? _selectedModelPath : null,
      scaleFactor: _upscaleScale,
      previewDir: p.join(tmp.path, 'beetle_upscale_preview'),
    );
    if (!mounted) return;
    if (res['success'] == true) {
      setState(() {
        _previewBefore = res['beforePath']?.toString();
        _previewAfter = res['afterPath']?.toString();
        _studioStatus = '${res['beforeWidth']}x${res['beforeHeight']} -> ${res['afterWidth']}x${res['afterHeight']}';
      });
    } else {
      setState(() => _studioStatus = res['error']?.toString() ?? 'Preview failed');
    }
  }

  Future<void> _runBatch(Map<String, dynamic> folder) async {
    setState(() {
      _batchRunning = true;
      _batchProgress = 0.0;
      _studioStatus = _tr('Traitement hors-jeu en cours…', 'Offline batch running…');
    });
    final res = await BeetleMetalInternalBridge.upscaleStudioStartBatch(
      dumpDir: folder['dumpPath']?.toString() ?? '',
      replacementsDir: folder['replacementsPath']?.toString() ?? '',
      backend: _upscaleBackend,
      modelPath: _upscaleBackend == 'coreml' ? _selectedModelPath : null,
      scaleFactor: _upscaleScale,
    );
    if (!mounted) return;
    setState(() {
      _batchRunning = false;
      _studioStatus = res['success'] == true
          ? MetalSettingsLocale.format(
              context,
              'Done: {processed} upscaled, {skipped} cached, {failed} failed.',
              'Terminé : {processed} traitées, {skipped} en cache, {failed} échecs.',
              <String, Object?>{
                'processed': res['processed'],
                'skipped': res['skipped'],
                'failed': res['failed'],
              },
            )
          : (res['error']?.toString() ?? 'Batch failed');
    });
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const scales = <int, String>{
      100: '1×',
      125: '1.25×',
      150: '1.5×',
      175: '1.75×',
      200: '2×',
      400: '4×',
      800: '8×',
      1600: '16×',
    };
    final aspectModes = <int, String>{
      0: _tr('Auto (4:3)', 'Auto (4:3)'),
      6: _tr('Étiré (plein écran)', 'Stretched (Full Screen)'),
      1: '16:9',
      2: '16:10',
      3: _tr('19,5:9', '19.5:9'),
      4: '20:9',
      5: '21:9',
      7: _tr('Échelle entière', 'Integer Scale'),
    };
    final texFilters = <int, String>{
      0: _tr('Nearest (PS1 exact)', 'Nearest (Exact PS1)'),
      1: _tr('Bilinéaire', 'Bilinear'),
      2: '3-Point',
      3: 'SABR (5-tap)',
      4: 'xBR',
      5: 'xBRZ',
      6: 'JINC2',
    };
    final postFilters = <int, String>{
      0: _tr('Aucun', 'None'),
      1: 'AMD FSR 1 (EASU + RCAS)',
      2: 'CAS',
      3: 'FXAA',
      4: 'Anime4K',
      5: _tr('CRT Rétro', 'Retro CRT'),
    };
    final smaaPresets = <int, String>{
      0: _tr('Désactivé', 'Off'),
      1: _tr('Bas', 'Low'),
      2: _tr('Moyen', 'Medium'),
      3: _tr('Élevé', 'High'),
      4: 'Ultra',
    };
    final controllerModes = <int, String>{
      Ps1ControllerMode.auto: _tr('Automatique', 'Automatic'),
      Ps1ControllerMode.digital: _tr('Manette PlayStation numérique', 'PlayStation Digital Controller'),
      Ps1ControllerMode.dualShockDigital: _tr('DualShock avec démarrage numérique', 'DualShock (Digital Startup)'),
      Ps1ControllerMode.dualShockAnalog: _tr('DualShock analogique', 'DualShock Analog'),
      Ps1ControllerMode.analogCompat: _tr('Contrôleur analogique compatible', 'Compatible Analog Controller'),
      Ps1ControllerMode.none: _tr('Aucun périphérique', 'No Peripheral'),
    };
    final leftStickDpadModes = <int, String>{
      0: _tr('Auto (jeux numériques 0x41)', 'Auto (Digital Games 0x41)'),
      1: _tr('Forcé (toujours actif)', 'Forced (Always Active)'),
      2: _tr('Désactivé', 'Off'),
    };
    final rightStickModes = <int, String>{
      Ps1RightStickMode.auto: _tr('Automatique (Caméra PS1 : Spyro→L2/R2…)', 'Automatic (PS1 Camera: Spyro→L2/R2…)'),
      Ps1RightStickMode.l2R2: _tr('Caméra L2 / R2 (Spyro, RPG…)', 'Camera L2 / R2 (Spyro, RPG…)'),
      Ps1RightStickMode.l2R2Inverted: _tr('Caméra L2 / R2 inversée', 'Camera L2 / R2 Inverted'),
      Ps1RightStickMode.l1R1: _tr('Caméra L1 / R1 (Silent Hill, Armored Core…)', 'Camera L1 / R1 (Silent Hill, Armored Core…)'),
      Ps1RightStickMode.l1R1Inverted: _tr('Caméra L1 / R1 inversée', 'Camera L1 / R1 Inverted'),
      Ps1RightStickMode.fourAxis: _tr('4 axes (L1/R1 + L2/R2)', '4-Axis (L1/R1 + L2/R2)'),
      Ps1RightStickMode.native: _tr('Natif (DualShock uniquement)', 'Native (DualShock Only)'),
    };
    String ctrlLabel(int mode) => controllerModes[mode] ?? controllerModes[Ps1ControllerMode.auto]!;
    String lsLabel(int mode) => leftStickDpadModes[mode] ?? leftStickDpadModes[0]!;
    String rsLabel(int mode) => rightStickModes[mode] ?? rightStickModes[Ps1RightStickMode.auto]!;
    final dumpFolders = (_studioScan['dumpFolders'] as List?) ?? const <dynamic>[];
    final models = (_studioScan['models'] as List?) ?? const <dynamic>[];

    return Scaffold(
      appBar: AppBar(title: Text(_tr('PlayStation — Beetle Metal & Upscale Studio', 'PlayStation — Beetle Metal & Upscale Studio'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // 1. Engine Coexistence Selector
          _sectionCard(
            theme,
            _tr('Moteur PlayStation', 'PlayStation Engine'),
            [
              ListTile(
                title: Text(_tr('Moteur actif', 'Active Engine')),
                subtitle: Text(_avail.available
                    ? '${_avail.metal4Supported ? 'Metal 4' : 'Metal 3'}: ${_avail.metalDevice} (ABI v${_avail.abiVersion})'
                    : _tr('BeetleMetalCore.framework non embarqué dans cette build', 'BeetleMetalCore.framework not bundled in this build')),
              ),
              SegmentedButton<Ps1EngineBackend>(
                segments: [
                  ButtonSegment(
                    value: Ps1EngineBackend.metalNative,
                    label: Text(_avail.metal4Supported
                        ? _tr('Metal 4 Natif', 'Metal 4 Native')
                        : _tr('Metal Natif', 'Metal Native')),
                  ),
                  const ButtonSegment(value: Ps1EngineBackend.libretroVulkan, label: Text('Vulkan HW')),
                  ButtonSegment(value: Ps1EngineBackend.libretroSoftware, label: Text(_tr('Logiciel', 'Software'))),
                ],
                selected: {_s.backend},
                onSelectionChanged: (v) => _update(_s.copyWith(backend: v.first)),
              ),
            ],
          ),

          // 1b. Unified PlayStation Catalogs (HD Textures, Skins, Enhancements, BIOS, Resolution)
          _sectionCard(
            theme,
            _tr('Catalogues unifiés PlayStation', 'Unified PlayStation Catalogues'),
            [
              Text(
                _tr(
                  'Accédez directement aux catalogues partagés de RewindBox pour PlayStation : packs de textures HD, skins tactiles, améliorations (PGXP / 16:9 / overclock) et vérification du BIOS.',
                  'Directly access RewindBox shared PlayStation catalogues: HD texture packs, controller skins, enhancements (PGXP / 16:9 / overclock), and BIOS verification.',
                ),
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (TextureCatalogService.supports('ps1'))
                    FilledButton.tonalIcon(
                      key: const ValueKey('ps1-metal-open-hd-catalog'),
                      onPressed: _openHdTextureCatalog,
                      icon: const Icon(Icons.hd_outlined),
                      label: Text(_tr('Catalogue Textures HD', 'HD Textures Catalogue')),
                    ),
                  OutlinedButton.icon(
                    key: const ValueKey('ps1-metal-open-skins'),
                    onPressed: () => Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => const LibretroSkinManagerScreen(console: 'psx'),
                      ),
                    ),
                    icon: const Icon(Icons.palette_outlined),
                    label: Text(_tr('Skins & Overlays', 'Skins & Overlays')),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('ps1-metal-open-enhancements'),
                    onPressed: () => Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => const EnhancementsCatalogScreen(),
                      ),
                    ),
                    icon: const Icon(Icons.auto_fix_high_outlined),
                    label: Text(_tr('Améliorations', 'Enhancements')),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('ps1-metal-open-bios'),
                    onPressed: () => Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => const LibretroBiosCheckerScreen(console: 'psx'),
                      ),
                    ),
                    icon: const Icon(Icons.verified_outlined),
                    label: Text(_tr('BIOS PlayStation', 'PlayStation BIOS')),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('ps1-metal-open-resolution'),
                    onPressed: () => Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => const LibretroResolutionScreen(console: 'psx'),
                      ),
                    ),
                    icon: const Icon(Icons.high_quality_outlined),
                    label: Text(_tr('Résolution & Image', 'Resolution & Picture')),
                  ),
                ],
              ),
            ],
          ),

          // 2. PlayStation Controllers & Compatibility (Per-Port & Per-Game)
          _sectionCard(
            theme,
            _tr('Manettes & Compatibilité PlayStation', 'PlayStation Controllers & Compatibility'),
            [
              Text(
                _tr(
                  'Le mode Automatique utilise la base native PS1 et démarre la DualShock en numérique (0x41) pour les anciens jeux (Tekken 1/2, Crash 1…), tout en basculant automatiquement en analogique (0x73) pour les jeux DualShock (Gran Turismo, Spyro…). Chaque jeu peut aussi être configuré séparément depuis le menu pause.',
                  'Automatic mode uses the native PS1 database and boots DualShock in digital mode (0x41) for early games (Tekken 1/2, Crash 1…), while switching to analog (0x73) automatically for DualShock games (Gran Turismo, Spyro…). Each game can also be overridden from the in-game pause menu.',
                ),
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField<int>(
                key: ValueKey('p1_${_s.port1ControllerMode}'),
                initialValue: controllerModes.containsKey(_s.port1ControllerMode)
                    ? _s.port1ControllerMode
                    : Ps1ControllerMode.auto,
                decoration: InputDecoration(labelText: _tr('Port 1 (par défaut)', 'Port 1 (Default)')),
                items: [for (final e in controllerModes.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(port1ControllerMode: v)); },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('p2_${_s.port2ControllerMode}'),
                initialValue: controllerModes.containsKey(_s.port2ControllerMode)
                    ? _s.port2ControllerMode
                    : Ps1ControllerMode.auto,
                decoration: InputDecoration(labelText: _tr('Port 2 (par défaut)', 'Port 2 (Default)')),
                items: [for (final e in controllerModes.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(port2ControllerMode: v)); },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('lsd_${_s.leftStickToDpad}'),
                initialValue: leftStickDpadModes.containsKey(_s.leftStickToDpad) ? _s.leftStickToDpad : 0,
                decoration: InputDecoration(labelText: _tr('Stick gauche → Croix directionnelle', 'Left Stick → D-Pad')),
                items: [for (final e in leftStickDpadModes.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(leftStickToDpad: v)); },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('rsc_${_s.rightStickCameraMode}'),
                initialValue: rightStickModes.containsKey(_s.rightStickCameraMode)
                    ? _s.rightStickCameraMode
                    : Ps1RightStickMode.auto,
                decoration: InputDecoration(labelText: _tr('Stick droit → Caméra PS1', 'Right Stick → PS1 Camera')),
                items: [for (final e in rightStickModes.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(rightStickCameraMode: v)); },
              ),
              const SizedBox(height: 4),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_tr('Vibrations (manette & téléphone)', 'Vibration (Controller & Phone Haptics)')),
                subtitle: Text(_tr(
                  'Désactivées par défaut pour éviter les vibrations continues du téléphone en jeu (collisions, accélérations).',
                  'Disabled by default to prevent continuous phone buzzing during gameplay (collisions, engine revving).',
                )),
                value: _s.rumbleEnabled,
                onChanged: (v) => _update(_s.copyWith(rumbleEnabled: v)),
              ),
              if (_gameCtrlOverrides.isNotEmpty) ...[
                const Divider(),
                Text(
                  _tr('Profils manettes par jeu', 'Per-Game Controller Overrides'),
                  style: theme.textTheme.labelLarge,
                ),
                for (final entry in _gameCtrlOverrides.entries)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(entry.key.replaceFirst(RegExp(r'^ps1/'), '')),
                    subtitle: Text([
                      'P1: ${ctrlLabel(entry.value['p1'] ?? _s.port1ControllerMode)}',
                      'P2: ${ctrlLabel(entry.value['p2'] ?? _s.port2ControllerMode)}',
                      if (entry.value['ls'] != null) 'SG: ${lsLabel(entry.value['ls']!)}',
                      if (entry.value['rs'] != null) 'SD: ${rsLabel(entry.value['rs']!)}',
                    ].join(' · ')),
                    trailing: IconButton(
                      tooltip: _tr('Réinitialiser ce jeu', 'Reset Game Override'),
                      icon: const Icon(Icons.restore),
                      onPressed: () async {
                        await BeetleMetalInternalService.clearGameControllerOverride(entry.key);
                        await _load();
                      },
                    ),
                  ),
              ],
            ],
          ),

          // 3. Internal Resolution & PS1 Accuracy
          _sectionCard(
            theme,
            _avail.metal4Supported
                ? _tr('Rendu Metal 4 & Précision PS1', 'Metal 4 Rendering & PS1 Accuracy')
                : _tr('Rendu Metal 3.0 & Précision PS1', 'Metal 3.0 Rendering & PS1 Accuracy'),
            [
              DropdownButtonFormField<int>(
                key: ValueKey('ps1_res_${_s.resolutionScaleX100}'),
                initialValue: scales.containsKey(_s.resolutionScaleX100) ? _s.resolutionScaleX100 : 400,
                decoration: InputDecoration(labelText: _tr('Résolution interne', 'Internal Resolution')),
                items: [for (final e in scales.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(resolutionScaleX100: v, resolutionExplicit: true)); },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('ps1_aspect_${_s.aspectMode}'),
                initialValue: aspectModes.containsKey(_s.aspectMode) ? _s.aspectMode : 0,
                decoration: InputDecoration(labelText: _tr('Format d’écran', 'Screen Format')),
                items: [for (final e in aspectModes.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(aspectMode: v)); },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('ps1_pgxp_${_s.pgxpMode}'),
                initialValue: _s.pgxpMode,
                decoration: InputDecoration(labelText: 'PGXP'),
                items: [
                  DropdownMenuItem(value: 0, child: Text(_tr('Désactivé', 'Off'))),
                  DropdownMenuItem(value: 1, child: Text(_tr('Mémoire uniquement', 'Memory Only'))),
                  DropdownMenuItem(value: 2, child: Text(_tr('Mémoire + CPU', 'Memory + CPU'))),
                ],
                onChanged: (v) { if (v != null) _update(_s.copyWith(pgxpMode: v)); },
              ),
              SwitchListTile(
                title: Text(_tr('Correction perspective textures PGXP', 'PGXP Perspective Textures')),
                value: _s.pgxpPerspectiveTex,
                onChanged: (v) => _update(_s.copyWith(pgxpPerspectiveTex: v)),
              ),
              SwitchListTile(
                title: Text(_tr('Widescreen 16:9', 'Widescreen Hack 16:9')),
                value: _s.widescreenHack,
                onChanged: (v) => _update(_s.copyWith(widescreenHack: v)),
              ),
              SwitchListTile(
                title: Text(_tr('Lissage adaptatif (régions sales)', 'Adaptive Smoothing (Dirty Regions)')),
                value: _s.adaptiveSmoothing,
                onChanged: (v) => _update(_s.copyWith(adaptiveSmoothing: v)),
              ),
              SwitchListTile(
                title: Text(_tr('Filtre chroma FMV MDEC', 'MDEC FMV Chroma Filter')),
                value: _s.mdecYuvFilter,
                onChanged: (v) => _update(_s.copyWith(mdecYuvFilter: v)),
              ),
              SwitchListTile(
                title: Text(_tr('Profondeur TBDR sans RAM (Memoryless)', 'TBDR Memoryless Depth')),
                value: _s.memorylessDepth,
                onChanged: (v) => _update(_s.copyWith(memorylessDepth: v)),
              ),
              SwitchListTile(
                title: Text(_tr('Afficher le HUD FPS natif / présenté', 'Show Native / Presented FPS HUD')),
                value: _s.showHud,
                onChanged: (v) => _update(_s.copyWith(showHud: v)),
              ),
            ],
          ),

          // 3. Texture Filters, Post-Processing, SMAA, MetalFX & Frame Interpolation
          _sectionCard(
            theme,
            _mfx('ps1SectionTitle'),
            [
              DropdownButtonFormField<int>(
                key: ValueKey('ps1_tex_${_s.textureFilter}'),
                initialValue: _s.textureFilter,
                decoration: InputDecoration(labelText: _tr('Filtre de textures', 'Texture Filter')),
                items: [for (final e in texFilters.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(textureFilter: v)); },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('ps1_post_${_s.postFilter}'),
                initialValue: _s.postFilter,
                decoration: InputDecoration(labelText: _tr('Post-traitement / Upscale', 'Post-Processing / Upscale')),
                items: [for (final e in postFilters.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(postFilter: v)); },
              ),
              _sliderRow(_tr('Netteté (RCAS/CAS)', 'Sharpness (RCAS/CAS)'), _s.sharpness, 0.0, 1.0,
                  (v) => _update(_s.copyWith(sharpness: v))),
              const Divider(),
              DropdownButtonFormField<int>(
                key: ValueKey('ps1_smaa_${_s.smaaPreset}'),
                initialValue: _s.smaaPreset,
                decoration: InputDecoration(labelText: 'SMAA'),
                items: [for (final e in smaaPresets.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(smaaPreset: v)); },
              ),
              if (_s.smaaPreset > 0) ...[
                SwitchListTile(
                  title: Text(_tr('Préserver le Pixel-Art', 'Preserve Pixel-Art')),
                  value: _s.smaaPixelArtPreserve,
                  onChanged: (v) => _update(_s.copyWith(smaaPixelArtPreserve: v)),
                ),
                SwitchListTile(
                  title: Text(_tr('Seuil adaptatif', 'Adaptive Threshold')),
                  value: _s.smaaAdaptiveThreshold,
                  onChanged: (v) => _update(_s.copyWith(smaaAdaptiveThreshold: v)),
                ),
                SwitchListTile(
                  title: Text(_tr('Espace linéaire', 'Linear Space')),
                  value: _s.smaaLinearSpace,
                  onChanged: (v) => _update(_s.copyWith(smaaLinearSpace: v)),
                ),
                _sliderRow(_tr('Seuil de contours SMAA', 'SMAA Edge Threshold'), _s.smaaEdgeThreshold, 0.03, 0.30,
                    (v) => _update(_s.copyWith(smaaEdgeThreshold: v))),
              ],
              const Divider(),
              SwitchListTile(
                title: Text(_mfx('ps1MetalFxTitle')),
                subtitle: Text(_avail.metalfxSpatialSupported
                    ? _mfx('ps1MetalFxSubtitle')
                    : _mfx('ps1MetalFxUnavailable')),
                value: _s.metalfxSpatial,
                onChanged: _avail.metalfxSpatialSupported ? (v) => _update(_s.copyWith(metalfxSpatial: v)) : null,
              ),
              SwitchListTile(
                title: Text(_mfx('ps1FiTitle')),
                subtitle: Text(_avail.metalfxFiSupported
                    ? _mfx('ps1FiSubtitle')
                    : _mfx('ps1FiUnavailable')),
                value: _s.frameInterpMode != 0,
                onChanged: _avail.metalfxFiSupported
                    ? (v) => _update(_s.copyWith(frameInterpMode: v ? 1 : 0))
                    : null,
              ),
              if (_s.frameInterpMode != 0) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 6, bottom: 4),
                  child: Text(
                    _mfx('ps1FiTargetHzLabel'),
                    style: theme.textTheme.labelMedium,
                  ),
                ),
                SegmentedButton<int>(
                  segments: [
                    ButtonSegment(value: 60, label: Text(_mfx('ps1Fi60Hz'))),
                    ButtonSegment(
                      value: 120,
                      enabled: _supports120Hz,
                      label: Text(
                        _supports120Hz
                            ? _mfx('ps1Fi120Hz')
                            : '${_mfx('ps1Fi120Hz')} (${_mfx('proMotionUnsupportedPhone')})',
                        style: _supports120Hz
                            ? null
                            : TextStyle(color: theme.disabledColor),
                      ),
                    ),
                  ],
                  selected: {(_supports120Hz && _s.frameInterpTargetHz >= 100) ? 120 : 60},
                  onSelectionChanged: (v) {
                    if (v.first >= 100 && !_supports120Hz) return;
                    _update(_s.copyWith(frameInterpTargetHz: v.first));
                  },
                ),
              ],
            ],
          ),

          // 4. HDR & Full Color Grading
          _sectionCard(
            theme,
            _tr('HDR & Étalonnage couleur complet', 'HDR & Full Color Grading'),
            [
              SwitchListTile(
                title: Text(_tr('Sortie HDR / EDR (écrans compatibles)', 'HDR / EDR Output (Compatible Displays)')),
                value: _s.hdrEnabled,
                onChanged: (v) => _update(_s.copyWith(hdrEnabled: v)),
              ),
              _sliderRow(_tr('Saturation', 'Saturation'), _s.saturation, 0.0, 2.0, (v) => _update(_s.copyWith(saturation: v))),
              _sliderRow(_tr('Luminosité', 'Brightness'), _s.brightness, -0.5, 0.5, (v) => _update(_s.copyWith(brightness: v))),
              _sliderRow(_tr('Contraste', 'Contrast'), _s.contrast, 0.5, 2.0, (v) => _update(_s.copyWith(contrast: v))),
              _sliderRow(_tr('Vibrance', 'Vibrance'), _s.vibrance, -1.0, 1.0, (v) => _update(_s.copyWith(vibrance: v))),
              _sliderRow(_tr('Exposition (EV)', 'Exposure (EV)'), _s.exposure, -2.0, 2.0, (v) => _update(_s.copyWith(exposure: v))),
              _sliderRow('Gamma', _s.gamma, 0.5, 2.5, (v) => _update(_s.copyWith(gamma: v))),
              _sliderRow(_tr('Température couleur', 'Color Temperature'), _s.colorTemperature, -1.0, 1.0, (v) => _update(_s.copyWith(colorTemperature: v))),
              _sliderRow('Bloom', _s.bloomIntensity, 0.0, 1.0, (v) => _update(_s.copyWith(bloomIntensity: v))),
              _sliderRow(_tr('Rayon Bloom', 'Bloom Radius'), _s.bloomRadius, 0.5, 4.0, (v) => _update(_s.copyWith(bloomRadius: v))),
              _sliderRow(_tr('Vignettage', 'Vignette'), _s.vignetteIntensity, 0.0, 1.0, (v) => _update(_s.copyWith(vignetteIntensity: v))),
              _sliderRow(_tr('Rayon vignettage', 'Vignette Radius'), _s.vignetteRadius, 0.2, 1.2, (v) => _update(_s.copyWith(vignetteRadius: v))),
              _sliderRow(_tr('Rehaussement ombres', 'Shadow Lift'), _s.shadowLift, -0.25, 0.25, (v) => _update(_s.copyWith(shadowLift: v))),
              _sliderRow(_tr('Atténuation hautes lumières', 'Highlight Roll-off'), _s.highlightRolloff, 0.0, 1.0, (v) => _update(_s.copyWith(highlightRolloff: v))),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => _update(_s.copyWith(
                    saturation: 1.0, brightness: 0.0, contrast: 1.0, vibrance: 0.0,
                    exposure: 0.0, gamma: 1.0, colorTemperature: 0.0,
                    bloomIntensity: 0.0, bloomRadius: 1.5, vignetteIntensity: 0.0,
                    vignetteRadius: 0.75, shadowLift: 0.0, highlightRolloff: 0.0,
                  )),
                  child: Text(_tr('Réinitialiser les couleurs', 'Reset Color Grading')),
                ),
              ),
            ],
          ),

          // 5. HD Textures & Offline Upscale Studio (MetalFX + Core ML)
          _sectionCard(
            theme,
            _tr('Textures HD & Upscale Studio (Hors-jeu)', 'HD Textures & Offline Upscale Studio'),
            [
              SwitchListTile(
                title: Text(_tr('Activer le remplacement de textures HD', 'Enable HD Texture Replacement')),
                subtitle: Text(_tr('Partagé avec Beetle PSX HW (Saves/Beetle PSX HW)', 'Shared with Beetle PSX HW (Saves/Beetle PSX HW)')),
                value: _s.hdTexturesEnabled,
                onChanged: (v) => _update(_s.copyWith(hdTexturesEnabled: v)),
              ),
              if (TextureCatalogService.supports('ps1'))
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton.tonalIcon(
                      onPressed: _openHdTextureCatalog,
                      icon: const Icon(Icons.cloud_download_outlined),
                      label: Text(_tr('Ouvrir le catalogue Packs HD (PS1)', 'Open PS1 HD Packs Catalogue')),
                    ),
                  ),
                ),
              SwitchListTile(
                title: Text(_tr('Dumper les textures en jeu pour Upscale Studio', 'Dump Textures In-Game for Upscale Studio')),
                value: _s.hdDumpEnabled,
                onChanged: (v) => _update(_s.copyWith(hdDumpEnabled: v)),
              ),
              const Divider(),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ChoiceChip(
                    label: const Text('MetalFX 2×'),
                    selected: _upscaleBackend == 'metalfx' && _upscaleScale == 2,
                    onSelected: (_) => setState(() { _upscaleBackend = 'metalfx'; _upscaleScale = 2; }),
                  ),
                  ChoiceChip(
                    label: const Text('MetalFX 4×'),
                    selected: _upscaleBackend == 'metalfx' && _upscaleScale == 4,
                    onSelected: (_) => setState(() { _upscaleBackend = 'metalfx'; _upscaleScale = 4; }),
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.upload_file, size: 18),
                    label: Text(_tr('Importer Core ML (.mlmodel/.mlpackage)', 'Import Core ML (.mlmodel/.mlpackage)')),
                    onPressed: _importCoreMlModel,
                  ),
                ],
              ),
              if (models.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final m in models)
                      ChoiceChip(
                        label: Text('Core ML: ${m['name']}'),
                        selected: _upscaleBackend == 'coreml' && _selectedModelPath == m['path'],
                        onSelected: (_) => setState(() {
                          _upscaleBackend = 'coreml';
                          _selectedModelPath = m['path']?.toString();
                        }),
                      ),
                  ],
                ),
              ],
              if (_studioStatus.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(_studioStatus, style: theme.textTheme.bodySmall),
                ),
              if (_batchRunning) ...[
                LinearProgressIndicator(value: _batchProgress > 0 ? _batchProgress : null),
                TextButton(
                  onPressed: BeetleMetalInternalBridge.upscaleStudioCancelBatch,
                  child: Text(_tr('Annuler le lot', 'Cancel Batch')),
                ),
              ],
              if (_previewBefore != null && _previewAfter != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    children: [
                      Expanded(child: Column(children: [
                        Text(_tr('Avant', 'Before')),
                        Image.file(File(_previewBefore!), height: 96, fit: BoxFit.contain, filterQuality: FilterQuality.none),
                      ])),
                      Expanded(child: Column(children: [
                        Text(_tr('Après', 'After')),
                        Image.file(File(_previewAfter!), height: 96, fit: BoxFit.contain),
                      ])),
                    ],
                  ),
                ),
              if (dumpFolders.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _tr(
                      'Aucun dossier de textures dumpées trouvé. Activez le dump en jeu, jouez quelques instants puis revenez ici.',
                      'No dumped texture folders found yet. Enable texture dumping, play briefly, then return here.',
                    ),
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              for (final raw in dumpFolders)
                if (raw is Map)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(raw['name']?.toString() ?? ''),
                    subtitle: Text('${raw['dumpedCount']} dump / ${raw['upscaledCount']} HD'),
                    trailing: Wrap(
                      spacing: 6,
                      children: [
                        OutlinedButton(
                          onPressed: _batchRunning ? null : () => _previewFolder(Map<String, dynamic>.from(raw)),
                          child: Text(_tr('Aperçu', 'Preview')),
                        ),
                        FilledButton(
                          onPressed: _batchRunning ? null : () => _runBatch(Map<String, dynamic>.from(raw)),
                          child: Text(_tr('Upscaler', 'Upscale')),
                        ),
                      ],
                    ),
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
            Text(title, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 10),
            ...children,
          ],
        ),
      ),
    );
  }

  Widget _sliderRow(String label, double value, double min, double max, ValueChanged<double> onChanged) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label),
            Text(value.toStringAsFixed(2)),
          ],
        ),
        Slider(value: value.clamp(min, max), min: min, max: max, onChanged: onChanged),
      ],
    );
  }
}
