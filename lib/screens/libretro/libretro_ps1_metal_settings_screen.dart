import 'dart:async';
import 'dart:io';

import 'package:beetle_metal_internal_bridge/beetle_metal_internal_bridge.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../services/beetle_metal_internal_service.dart';
import '../../services/libretro_internal_service.dart';

/// PlayStation 1 Native Metal 3.0 Settings & Offline Upscale Studio Screen.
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

  bool get _fr => Localizations.localeOf(context).languageCode.toLowerCase().startsWith('fr');
  String _tr(String fr, String en) => _fr ? fr : en;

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
      } else if (event['event'] == 'graphicsConfigChanged' || event['event'] == 'sessionEnded') {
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
      _studioScan = scan;
      _batchRunning = scan['batchRunning'] == true;
    });
  }

  Future<void> _update(BeetleMetalSettings next) async {
    setState(() => _s = next);
    await BeetleMetalInternalService.saveSettings(next);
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
        _studioStatus = _tr('Modèle Core ML importé : ${res['name']}', 'Imported Core ML model: ${res['name']}');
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
          ? _tr(
              'Terminé : ${res['processed']} traitées, ${res['skipped']} en cache, ${res['failed']} échecs.',
              'Done: ${res['processed']} upscaled, ${res['skipped']} cached, ${res['failed']} failed.',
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
                    ? 'Metal: ${_avail.metalDevice} (ABI v${_avail.abiVersion})'
                    : _tr('BeetleMetalCore.framework non embarqué dans cette build', 'BeetleMetalCore.framework not bundled in this build')),
              ),
              SegmentedButton<Ps1EngineBackend>(
                segments: [
                  ButtonSegment(value: Ps1EngineBackend.metalNative, label: Text(_tr('Metal Natif', 'Metal Native'))),
                  const ButtonSegment(value: Ps1EngineBackend.libretroVulkan, label: Text('Vulkan HW')),
                  ButtonSegment(value: Ps1EngineBackend.libretroSoftware, label: Text(_tr('Logiciel', 'Software'))),
                ],
                selected: {_s.backend},
                onSelectionChanged: (v) => _update(_s.copyWith(backend: v.first)),
              ),
            ],
          ),

          // 2. Internal Resolution & PS1 Accuracy
          _sectionCard(
            theme,
            _tr('Rendu Metal 3.0 & Précision PS1', 'Metal 3.0 Rendering & PS1 Accuracy'),
            [
              DropdownButtonFormField<int>(
                initialValue: scales.containsKey(_s.resolutionScaleX100) ? _s.resolutionScaleX100 : 400,
                decoration: InputDecoration(labelText: _tr('Résolution interne', 'Internal Resolution')),
                items: [for (final e in scales.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(resolutionScaleX100: v, resolutionExplicit: true)); },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                initialValue: aspectModes.containsKey(_s.aspectMode) ? _s.aspectMode : 0,
                decoration: InputDecoration(labelText: _tr('Format d’écran', 'Screen Format')),
                items: [for (final e in aspectModes.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(aspectMode: v)); },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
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
            _tr('Filtres, SMAA, MetalFX & Interpolation', 'Filters, SMAA, MetalFX & Frame Interpolation'),
            [
              DropdownButtonFormField<int>(
                initialValue: _s.textureFilter,
                decoration: InputDecoration(labelText: _tr('Filtre de textures', 'Texture Filter')),
                items: [for (final e in texFilters.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(textureFilter: v)); },
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                initialValue: _s.postFilter,
                decoration: InputDecoration(labelText: _tr('Post-traitement / Upscale', 'Post-Processing / Upscale')),
                items: [for (final e in postFilters.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) { if (v != null) _update(_s.copyWith(postFilter: v)); },
              ),
              _sliderRow(_tr('Netteté (RCAS/CAS)', 'Sharpness (RCAS/CAS)'), _s.sharpness, 0.0, 1.0,
                  (v) => _update(_s.copyWith(sharpness: v))),
              const Divider(),
              DropdownButtonFormField<int>(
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
                title: const Text('MetalFX Spatial'),
                subtitle: Text(_tr(
                  'MetalFX Temporal n’est pas simulé : la PS1 ne produit ni vecteurs de mouvement ni Z-buffer caméra.',
                  'MetalFX Temporal is intentionally omitted: PS1 lacks camera depth & true motion vectors.',
                )),
                value: _s.metalfxSpatial,
                onChanged: _avail.metalfxSpatialSupported ? (v) => _update(_s.copyWith(metalfxSpatial: v)) : null,
              ),
              DropdownButtonFormField<int>(
                initialValue: _s.frameInterpMode,
                decoration: InputDecoration(
                  labelText: _tr('Interpolation d’images (désactivée par défaut)', 'Frame Interpolation (Off by default)'),
                ),
                items: [
                  DropdownMenuItem(value: 0, child: Text(_tr('Désactivée', 'Off'))),
                  DropdownMenuItem(value: 1, child: Text('MetalFX FI (iOS 26+${_avail.metalfxFiSupported ? "" : " — N/A"})')),
                  DropdownMenuItem(value: 2, child: Text('VideoToolbox FI (iOS 26+${_avail.vtFiSupported ? "" : " — N/A"})')),
                ],
                onChanged: (v) { if (v != null) _update(_s.copyWith(frameInterpMode: v)); },
              ),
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
