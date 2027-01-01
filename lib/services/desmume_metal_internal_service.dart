import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:desmume_metal_internal_bridge/desmume_metal_internal_bridge.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/game_model.dart';
import '../models/system_model.dart';
import 'archive_service.dart';
import 'diagnostics_directory.dart';
import 'libretro_internal_service.dart';
import 'local_dev_vpn_route_service.dart';
import 'logger_service.dart';
import 'pairing_file_service.dart';
import 'launch_prerequisites.dart';
import 'retro_achievements_identity.dart';
import 'retro_achievements_session_service.dart';
import 'retroachievements_hash_service.dart';

/// Nintendo DS emulation engine selection.
///
/// [metalNative] is the default engine (`DesmumeMetalCore.framework`, native
/// Apple Metal 4 on iOS 26+ with Metal 3 fallback on iOS 18–25).
/// [libretro] keeps the existing embedded Libretro DeSmuME core available as
/// a user-selectable backup sharing the same canonical saves, savestates, and BIOS.
enum NdsEngineBackend {
  /// Standalone Apple Metal 4 native Nintendo DS engine (default).
  metalNative,

  /// Existing embedded Libretro DeSmuME core (user-selectable backup).
  libretro,
}

/// Per-game & default Lighting settings matching the RewindBox Lighting panel.
class DesmumeMetalLightingSettings {
  const DesmumeMetalLightingSettings({
    this.aoMode = 0, // 0=Off, 1=SSAO, 2=MXAO
    this.aoDistance = 1.2, // 0.4 .. 3.0
    this.smoothedModels = false,
    this.billboardModels = false,
    this.sunShadows = false,
    this.rimLight = false,
  });

  final int aoMode;
  final double aoDistance;
  final bool smoothedModels;
  final bool billboardModels;
  final bool sunShadows;
  final bool rimLight;

  static const DesmumeMetalLightingSettings off = DesmumeMetalLightingSettings();
  static const DesmumeMetalLightingSettings presetDefaults = DesmumeMetalLightingSettings(
    aoMode: 2,
    aoDistance: 1.2,
    smoothedModels: true,
    billboardModels: true,
    sunShadows: true,
    rimLight: true,
  );

  bool get anyEnabled =>
      aoMode > 0 || smoothedModels || billboardModels || sunShadows || rimLight;

  DesmumeMetalLightingSettings copyWith({
    int? aoMode,
    double? aoDistance,
    bool? smoothedModels,
    bool? billboardModels,
    bool? sunShadows,
    bool? rimLight,
  }) {
    return DesmumeMetalLightingSettings(
      aoMode: (aoMode ?? this.aoMode).clamp(0, 2),
      aoDistance: (aoDistance ?? this.aoDistance).clamp(0.4, 3.0),
      smoothedModels: smoothedModels ?? this.smoothedModels,
      billboardModels: billboardModels ?? this.billboardModels,
      sunShadows: sunShadows ?? this.sunShadows,
      rimLight: rimLight ?? this.rimLight,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'aoMode': aoMode,
    'aoDistance': double.parse(aoDistance.toStringAsFixed(2)),
    'smoothedModels': smoothedModels,
    'billboardModels': billboardModels,
    'sunShadows': sunShadows,
    'rimLight': rimLight,
  };

  factory DesmumeMetalLightingSettings.fromJson(Map<String, dynamic> j) {
    int i(String k, int d) => (j[k] as num?)?.toInt() ?? d;
    double f(String k, double d) => (j[k] as num?)?.toDouble() ?? d;
    bool b(String k, bool d) => (j[k] is bool) ? j[k] as bool : d;
    return DesmumeMetalLightingSettings(
      aoMode: i('aoMode', 0).clamp(0, 2),
      aoDistance: f('aoDistance', 1.2).clamp(0.4, 3.0),
      smoothedModels: b('smoothedModels', false),
      billboardModels: b('billboardModels', false),
      sunShadows: b('sunShadows', false),
      rimLight: b('rimLight', false),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is DesmumeMetalLightingSettings &&
          other.aoMode == aoMode &&
          (other.aoDistance - aoDistance).abs() < 0.005 &&
          other.smoothedModels == smoothedModels &&
          other.billboardModels == billboardModels &&
          other.sunShadows == sunShadows &&
          other.rimLight == rimLight);

  @override
  int get hashCode => Object.hash(
        aoMode,
        (aoDistance * 100).round(),
        smoothedModels,
        billboardModels,
        sunShadows,
        rimLight,
      );
}

/// Complete persisted settings for RewindBox's DeSmuME Metal 4 Native DS engine.
class DesmumeMetalSettings {
  const DesmumeMetalSettings({
    this.backend = NdsEngineBackend.metalNative,
    this.rendererMode = 0, // 0=Metal 4 HW, 1=Software Reference
    this.resolutionScale = 4, // 1..10 (default 4x = 1024x768 per DS screen)
    this.layoutMode = 0, // 0=Auto, 1=Top/Bottom, 2=Side-by-Side, 3=HybridTop, 4=TopOnly, 5=BottomOnly
    this.swapScreens = false,
    this.screenGap = 0, // 0..64 px
    this.textureSmoothing = false,
    this.textureScaling = 1, // 1=Native, 2=2x, 4=4x
    this.textureFilterMode = 2, // 2=Anime4K HD (Preset ON), 3=Native (Preset OFF)
    this.edgeMarking = true,
    this.fogEnabled = true,
    this.postFilter = 1, // 0=Nearest, 1=Bilinear, 2=DS LCD Grid, 3=CAS Sharp, 4=2D Sharp, 5=2D xBRZ, 6=HD Smooth, 7=Smooth Text
    this.sharpness = 0.25,
    this.metalfxSpatial = false,
    this.frameInterpMode = 0, // 0=Off, 1=MetalFX Frame Interpolation (iOS 26+)
    this.frameInterpTargetHz = 120,
    this.saturation = 1.0,
    this.brightness = 0.0,
    this.contrast = 1.0,
    this.gamma = 1.0,
    this.cpuMode = 0, // 0=Auto (JIT/Cached), 1=JIT, 2=Cached, 3=Interpreter
    this.jitBlockSize = 100,
    this.useExternalBios = false,
    this.showHud = true,
    this.micMode = 0, // 0=Simulated Noise (L2/Menu), 1=Real iPhone Microphone
    this.msaaSamples = 1, // 1=Off, 2=2x MSAA, 4=4x MSAA (TBDR Memoryless)
    this.shadowMode = 0, // 0=DS Native, 1=Subtle GTAO + Soft Shadows, 2=Rich Soft Shadows
    this.smaaPreset = 0, // 0=Off, 1=Medium SMAA 1x, 2=High SMAA 1x
    this.visualTheme = 0, // 0=Auto, 1=Racing, 2=Cozy, 3=Adventure, 4=RPG, 5=2D/Hybrid
    this.gameVisualThemes = const <String, int>{},
    this.lighting = DesmumeMetalLightingSettings.off,
    this.gameLightingOverrides = const <String, DesmumeMetalLightingSettings>{},
  });

  final NdsEngineBackend backend;
  final int rendererMode;
  final int resolutionScale;
  final int layoutMode;
  final bool swapScreens;
  final int screenGap;
  final bool textureSmoothing;
  final int textureScaling;
  final int textureFilterMode;
  final bool edgeMarking;
  final bool fogEnabled;
  final int postFilter;
  final double sharpness;
  final bool metalfxSpatial;
  final int frameInterpMode;
  final int frameInterpTargetHz;
  final double saturation;
  final double brightness;
  final double contrast;
  final double gamma;
  final int cpuMode;
  final int jitBlockSize;
  final bool useExternalBios;
  final bool showHud;
  final int micMode;
  final int msaaSamples;
  final int shadowMode;
  final int smaaPreset;
  final int visualTheme;
  final Map<String, int> gameVisualThemes;
  final DesmumeMetalLightingSettings lighting;
  final Map<String, DesmumeMetalLightingSettings> gameLightingOverrides;

  static const DesmumeMetalSettings defaults = DesmumeMetalSettings();

  bool hasLightingOverrideFor(String gameKey) =>
      gameKey.isNotEmpty && gameLightingOverrides.containsKey(gameKey);

  /// Effective Lighting config for a specific game key, falling back to global [lighting].
  DesmumeMetalLightingSettings effectiveLightingFor(String gameKey) {
    if (gameKey.isNotEmpty) {
      final ov = gameLightingOverrides[gameKey];
      if (ov != null) return ov;
    }
    return lighting;
  }

  /// Stores a per-game Lighting override.
  DesmumeMetalSettings withGameLightingOverride(
    String gameKey,
    DesmumeMetalLightingSettings cfg,
  ) {
    if (gameKey.isEmpty) return this;
    final next = Map<String, DesmumeMetalLightingSettings>.from(gameLightingOverrides);
    next[gameKey] = cfg;
    return copyWith(gameLightingOverrides: next);
  }

  /// Clears a per-game Lighting override.
  DesmumeMetalSettings withoutGameLightingOverride(String gameKey) {
    if (gameKey.isEmpty || !gameLightingOverrides.containsKey(gameKey)) return this;
    final next = Map<String, DesmumeMetalLightingSettings>.from(gameLightingOverrides)
      ..remove(gameKey);
    return copyWith(gameLightingOverrides: next);
  }

  /// Effective visual theme (0..5) for a specific game key, falling back to global [visualTheme].
  int effectiveVisualThemeFor(String gameKey) =>
      (gameVisualThemes[gameKey] ?? visualTheme).clamp(0, 5);

  /// Sets or clears a per-game visual theme override.
  DesmumeMetalSettings withGameVisualTheme(String gameKey, int theme) {
    final norm = theme.clamp(0, 5);
    final next = Map<String, int>.from(gameVisualThemes);
    if (norm == visualTheme) {
      next.remove(gameKey);
    } else {
      next[gameKey] = norm;
    }
    return copyWith(gameVisualThemes: next);
  }

  /// Whether anti-pixel smooth 2D text (Flex Font) reconstruction is active.
  bool get smoothTextEnabled => postFilter == 6 || postFilter == 7;

  /// Whether the single unified all-max RewindBox preset is active.
  bool get rewindBoxPresetEnabled =>
      shadowMode > 0 || smaaPreset > 0 || textureScaling > 1 || postFilter == 6 || lighting.anyEnabled;

  /// Unified RewindBox preset index (kept for compatibility): 0 = DS Natif, 2 = All-Max.
  int get rewindBoxPreset => rewindBoxPresetEnabled ? 2 : 0;

  /// Toggles the single unified RewindBox preset (ON activates ALL enhancements + MetalFX upscaler + Anime4K HD automatically).
  DesmumeMetalSettings withRewindBoxPreset(bool enabled, {bool? smoothText}) {
    if (!enabled) {
      final wantSmooth = smoothText ?? false;
      return copyWith(
        shadowMode: 0,
        smaaPreset: 0,
        msaaSamples: 1,
        textureScaling: 1,
        textureFilterMode: 3,
        textureSmoothing: false,
        metalfxSpatial: false,
        postFilter: wantSmooth ? 7 : 1,
        lighting: DesmumeMetalLightingSettings.off,
      );
    }
    final wantSmooth = smoothText ?? true;
    return copyWith(
      shadowMode: 2,
      smaaPreset: 2,
      msaaSamples: 1,
      textureScaling: 4,
      textureFilterMode: 2,
      textureSmoothing: true,
      metalfxSpatial: true,
      postFilter: wantSmooth ? 6 : 1,
      lighting: DesmumeMetalLightingSettings.presetDefaults,
    );
  }

  /// Normalizes texture filter selection (only Anime4K HD [2] and Native [3] remain; reDS removed).
  DesmumeMetalSettings withTextureFilterMode(int mode) {
    final nextMode = (mode == 3) ? 3 : 2;
    if (!rewindBoxPresetEnabled) {
      return copyWith(textureFilterMode: 3);
    }
    final isNativeTex = nextMode == 3;
    return copyWith(
      textureFilterMode: nextMode,
      textureScaling: isNativeTex ? 1 : 4,
      textureSmoothing: !isNativeTex,
      postFilter: isNativeTex ? 0 : 6,
    );
  }

  /// Toggles anti-pixel smooth 2D text (Flex Font) while preserving the active preset's 3D behavior.
  DesmumeMetalSettings withSmoothText(bool enabled) {
    if (!enabled) {
      return copyWith(postFilter: 1);
    }
    return copyWith(postFilter: rewindBoxPresetEnabled ? 6 : 7);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'backend': backend.name,
    'rendererMode': rendererMode,
    'resolutionScale': resolutionScale,
    'layoutMode': layoutMode,
    'swapScreens': swapScreens,
    'screenGap': screenGap,
    'textureSmoothing': textureSmoothing,
    'textureScaling': textureScaling,
    'textureFilterMode': textureFilterMode,
    'textureFilterVersion': 3,
    'edgeMarking': edgeMarking,
    'fogEnabled': fogEnabled,
    'postFilter': postFilter,
    'sharpness': sharpness,
    'metalfxSpatial': metalfxSpatial,
    'frameInterpMode': frameInterpMode,
    'frameInterpTargetHz': frameInterpTargetHz,
    'saturation': saturation,
    'brightness': brightness,
    'contrast': contrast,
    'gamma': gamma,
    'cpuMode': cpuMode,
    'jitBlockSize': jitBlockSize,
    'useExternalBios': useExternalBios,
    'showHud': showHud,
    'micMode': micMode,
    'msaaSamples': msaaSamples,
    'shadowMode': shadowMode,
    'smaaPreset': smaaPreset,
    'visualTheme': visualTheme,
    if (gameVisualThemes.isNotEmpty) 'gameVisualThemes': gameVisualThemes,
    'lighting': lighting.toJson(),
    if (gameLightingOverrides.isNotEmpty)
      'gameLightingOverrides': <String, Object?>{
        for (final entry in gameLightingOverrides.entries)
          entry.key: entry.value.toJson(),
      },
  };

  factory DesmumeMetalSettings.fromJson(Map<String, dynamic> j) {
    NdsEngineBackend parseBackend(Object? v) {
      final s = v?.toString() ?? '';
      if (s == NdsEngineBackend.libretro.name) return NdsEngineBackend.libretro;
      return NdsEngineBackend.metalNative;
    }

    int i(String k, int d) => (j[k] as num?)?.toInt() ?? d;
    double f(String k, double d) => (j[k] as num?)?.toDouble() ?? d;
    bool b(String k, bool d) => (j[k] is bool) ? j[k] as bool : d;

    final parsedShadowMode = i('shadowMode', 0).clamp(0, 2);
    final rawLighting = j['lighting'];
    final parsedLighting = rawLighting is Map
        ? DesmumeMetalLightingSettings.fromJson(Map<String, dynamic>.from(rawLighting))
        : (parsedShadowMode > 0
            ? DesmumeMetalLightingSettings.presetDefaults
            : DesmumeMetalLightingSettings.off);
    final parsedOverrides = <String, DesmumeMetalLightingSettings>{};
    final rawOverrides = j['gameLightingOverrides'];
    if (rawOverrides is Map) {
      for (final entry in rawOverrides.entries) {
        final k = entry.key?.toString() ?? '';
        final v = entry.value;
        if (k.isNotEmpty && v is Map) {
          parsedOverrides[k] = DesmumeMetalLightingSettings.fromJson(
            Map<String, dynamic>.from(v),
          );
        }
      }
    }

    final parsedTexScale = switch (i('textureScaling', 1)) { 2 => 2, 4 => 4, _ => 1 };
    final parsedPostFilter = i('postFilter', 1).clamp(0, 7);
    final parsedSmaa = i('smaaPreset', 0).clamp(0, 2);
    final parsedPresetOn = parsedShadowMode > 0 ||
        parsedSmaa > 0 ||
        parsedTexScale > 1 ||
        parsedPostFilter == 6 ||
        parsedLighting.anyEnabled;
    final texFilterVer = i('textureFilterVersion', 1);
    final rawTexFilter = i('textureFilterMode', parsedPresetOn ? 2 : 3).clamp(0, 3);
    final migratedTexFilter = parsedPresetOn ? 2 : 3;
    final needsV3Migration = (texFilterVer < 3) || (rawTexFilter != migratedTexFilter);

    return DesmumeMetalSettings(
      backend: parseBackend(j['backend']),
      rendererMode: i('rendererMode', 0).clamp(0, 1),
      resolutionScale: i('resolutionScale', 4).clamp(1, 10),
      layoutMode: i('layoutMode', 0).clamp(0, 7),
      swapScreens: b('swapScreens', false),
      screenGap: i('screenGap', 0).clamp(0, 64),
      textureSmoothing: parsedPresetOn ? true : false,
      textureScaling: parsedPresetOn ? (needsV3Migration ? 4 : parsedTexScale) : 1,
      textureFilterMode: migratedTexFilter,
      edgeMarking: b('edgeMarking', true),
      fogEnabled: b('fogEnabled', true),
      postFilter: parsedPresetOn ? (needsV3Migration ? 6 : parsedPostFilter) : parsedPostFilter,
      sharpness: f('sharpness', 0.25).clamp(0.0, 1.0),
      metalfxSpatial: b('metalfxSpatial', false),
      frameInterpMode: i('frameInterpMode', 0).clamp(0, 1),
      frameInterpTargetHz: i('frameInterpTargetHz', 120) >= 100 ? 120 : 60,
      saturation: f('saturation', 1.0).clamp(0.0, 2.0),
      brightness: f('brightness', 0.0).clamp(-0.5, 0.5),
      contrast: f('contrast', 1.0).clamp(0.5, 2.0),
      gamma: f('gamma', 1.0).clamp(0.5, 2.5),
      cpuMode: i('cpuMode', 0).clamp(0, 3),
      jitBlockSize: i('jitBlockSize', 100).clamp(1, 100),
      useExternalBios: b('useExternalBios', false),
      showHud: b('showHud', true),
      micMode: i('micMode', 0).clamp(0, 1),
      msaaSamples: switch (i('msaaSamples', 1)) { 2 => 2, 4 => 4, _ => 1 },
      shadowMode: parsedShadowMode,
      smaaPreset: i('smaaPreset', 0).clamp(0, 2),
      visualTheme: i('visualTheme', 0).clamp(0, 5),
      gameVisualThemes: () {
        final raw = j['gameVisualThemes'];
        if (raw is! Map) return const <String, int>{};
        final out = <String, int>{};
        for (final entry in raw.entries) {
          final k = entry.key?.toString() ?? '';
          final v = entry.value;
          if (k.isNotEmpty && v is num) {
            out[k] = v.toInt().clamp(0, 5);
          }
        }
        return out;
      }(),
      lighting: parsedLighting,
      gameLightingOverrides: parsedOverrides,
    );
  }

  DesmumeMetalSettings copyWith({
    NdsEngineBackend? backend,
    int? rendererMode,
    int? resolutionScale,
    int? layoutMode,
    bool? swapScreens,
    int? screenGap,
    bool? textureSmoothing,
    int? textureScaling,
    int? textureFilterMode,
    bool? edgeMarking,
    bool? fogEnabled,
    int? postFilter,
    double? sharpness,
    bool? metalfxSpatial,
    int? frameInterpMode,
    int? frameInterpTargetHz,
    double? saturation,
    double? brightness,
    double? contrast,
    double? gamma,
    int? cpuMode,
    int? jitBlockSize,
    bool? useExternalBios,
    bool? showHud,
    int? micMode,
    int? msaaSamples,
    int? shadowMode,
    int? smaaPreset,
    int? visualTheme,
    Map<String, int>? gameVisualThemes,
    DesmumeMetalLightingSettings? lighting,
    Map<String, DesmumeMetalLightingSettings>? gameLightingOverrides,
  }) {
    return DesmumeMetalSettings(
      backend: backend ?? this.backend,
      rendererMode: rendererMode ?? this.rendererMode,
      resolutionScale: resolutionScale ?? this.resolutionScale,
      layoutMode: layoutMode ?? this.layoutMode,
      swapScreens: swapScreens ?? this.swapScreens,
      screenGap: screenGap ?? this.screenGap,
      textureSmoothing: textureSmoothing ?? this.textureSmoothing,
      textureScaling: textureScaling ?? this.textureScaling,
      textureFilterMode: textureFilterMode ?? this.textureFilterMode,
      edgeMarking: edgeMarking ?? this.edgeMarking,
      fogEnabled: fogEnabled ?? this.fogEnabled,
      postFilter: postFilter ?? this.postFilter,
      sharpness: sharpness ?? this.sharpness,
      metalfxSpatial: metalfxSpatial ?? this.metalfxSpatial,
      frameInterpMode: frameInterpMode ?? this.frameInterpMode,
      frameInterpTargetHz: frameInterpTargetHz ?? this.frameInterpTargetHz,
      saturation: saturation ?? this.saturation,
      brightness: brightness ?? this.brightness,
      contrast: contrast ?? this.contrast,
      gamma: gamma ?? this.gamma,
      cpuMode: cpuMode ?? this.cpuMode,
      jitBlockSize: jitBlockSize ?? this.jitBlockSize,
      useExternalBios: useExternalBios ?? this.useExternalBios,
      showHud: showHud ?? this.showHud,
      micMode: micMode ?? this.micMode,
      msaaSamples: msaaSamples ?? this.msaaSamples,
      shadowMode: shadowMode ?? this.shadowMode,
      smaaPreset: smaaPreset ?? this.smaaPreset,
      visualTheme: visualTheme ?? this.visualTheme,
      gameVisualThemes: gameVisualThemes ?? this.gameVisualThemes,
      lighting: lighting ?? this.lighting,
      gameLightingOverrides: gameLightingOverrides ?? this.gameLightingOverrides,
    );
  }
}

class DesmumeMetalLaunchOutcome {
  const DesmumeMetalLaunchOutcome.ok({
    required this.jitActive,
    required this.resolutionScale,
    required this.coreVersion,
    this.jitPairingExpired = false,
  }) : success = true,
       errorCode = null,
       errorMessage = null,
       technicalDetails = null;

  const DesmumeMetalLaunchOutcome.failure({
    required this.errorCode,
    required this.errorMessage,
    this.technicalDetails,
  }) : success = false,
       jitActive = false,
       resolutionScale = 1,
       coreVersion = '',
       jitPairingExpired = false;

  final bool success;
  final bool jitActive;
  final int resolutionScale;
  final String coreVersion;
  final bool jitPairingExpired;
  final String? errorCode;
  final String? errorMessage;
  final String? technicalDetails;
}

/// Manages RewindBox's standalone native Apple Metal 4 Nintendo DS engine
/// (`DesmumeMetalCore.framework`), default engine for Nintendo DS while keeping
/// embedded Libretro DeSmuME available as a user-selectable backup sharing the
/// same canonical saves (`Documents/Libretro/Saves/DeSmuME`), savestates
/// (`Documents/Libretro/States/DeSmuME`), and BIOS (`Documents/Libretro/System`).
abstract final class DesmumeMetalInternalService {
  static const String sessionExecutable = 'ios_desmume_metal_internal';
  static const String _prefSettingsJson = 'nds_desmume_metal_settings_v1';
  static const int _jitArenaBytes = 64 * 1024 * 1024;
  static final _log = LoggerService.instance;
  static StreamSubscription<Map<String, dynamic>>? _livePersistSub;

  static void _ensureLiveConfigPersistence() {
    if (_livePersistSub != null || !Platform.isIOS) return;
    _livePersistSub = DesmumeMetalInternalBridge.sessionEvents.listen((event) {
      if (event['event'] == 'settingsChanged') {
        unawaited(_persistLiveSettingsUpdate(event));
      }
    });
  }

  static Future<void> _persistLiveSettingsUpdate(Map<String, dynamic> event) async {
    try {
      final cur = await loadSettings();
      var updated = cur.copyWith(
        resolutionScale: (event['resolutionScale'] as num?)?.toInt().clamp(1, 10) ?? cur.resolutionScale,
        rendererMode: (event['rendererMode'] as num?)?.toInt().clamp(0, 1) ?? cur.rendererMode,
        layoutMode: (event['layoutMode'] as num?)?.toInt().clamp(0, 7) ?? cur.layoutMode,
        swapScreens: (event['swapScreens'] is bool) ? event['swapScreens'] as bool : cur.swapScreens,
        postFilter: (event['postFilter'] as num?)?.toInt().clamp(0, 7) ?? cur.postFilter,
        textureSmoothing: (event['textureSmoothing'] is bool) ? event['textureSmoothing'] as bool : cur.textureSmoothing,
        textureScaling: switch ((event['textureScaling'] as num?)?.toInt()) { 2 => 2, 4 => 4, 1 => 1, _ => cur.textureScaling },
        textureFilterMode: (event['textureFilterMode'] as num?) != null
            ? (((event['textureFilterMode'] as num).toInt() == 3) ? 3 : 2)
            : cur.textureFilterMode,
        edgeMarking: (event['edgeMarking'] is bool) ? event['edgeMarking'] as bool : cur.edgeMarking,
        fogEnabled: (event['fogEnabled'] is bool) ? event['fogEnabled'] as bool : cur.fogEnabled,
        metalfxSpatial: (event['metalfxSpatial'] is bool) ? event['metalfxSpatial'] as bool : cur.metalfxSpatial,
        frameInterpMode: (event['frameInterpMode'] as num?)?.toInt().clamp(0, 1) ?? cur.frameInterpMode,
        frameInterpTargetHz: (event['frameInterpTargetHz'] as num?) != null
            ? (((event['frameInterpTargetHz'] as num).toInt() >= 100) ? 120 : 60)
            : cur.frameInterpTargetHz,
        showHud: (event['showHud'] is bool) ? event['showHud'] as bool : cur.showHud,
        micMode: (event['micMode'] as num?)?.toInt().clamp(0, 1) ?? cur.micMode,
        msaaSamples: switch ((event['msaaSamples'] as num?)?.toInt()) { 2 => 2, 4 => 4, 1 => 1, _ => cur.msaaSamples },
        shadowMode: (event['shadowMode'] as num?)?.toInt().clamp(0, 2) ?? cur.shadowMode,
        smaaPreset: (event['smaaPreset'] as num?)?.toInt().clamp(0, 2) ?? cur.smaaPreset,
      );
      if (event['visualThemePerGame'] == true &&
          event['gameKey'] is String &&
          (event['gameKey'] as String).isNotEmpty &&
          event['visualTheme'] is num) {
        updated = updated.withGameVisualTheme(
          event['gameKey'] as String,
          (event['visualTheme'] as num).toInt(),
        );
      }
      final gKey = (event['gameKey'] is String) ? (event['gameKey'] as String) : '';
      if (event['lightingPerGameReset'] == true && gKey.isNotEmpty) {
        updated = updated.withoutGameLightingOverride(gKey);
      } else if (event['lightingPerGame'] == true && gKey.isNotEmpty) {
        final nextLighting = cur.effectiveLightingFor(gKey).copyWith(
          aoMode: (event['aoMode'] as num?)?.toInt(),
          aoDistance: (event['aoDistance'] as num?)?.toDouble(),
          smoothedModels: event['smoothedModels'] is bool ? event['smoothedModels'] as bool : null,
          billboardModels: event['billboardModels'] is bool ? event['billboardModels'] as bool : null,
          sunShadows: event['sunShadows'] is bool ? event['sunShadows'] as bool : null,
          rimLight: event['rimLight'] is bool ? event['rimLight'] as bool : null,
        );
        updated = updated.withGameLightingOverride(gKey, nextLighting);
      } else if (event['aoMode'] is num) {
        updated = updated.copyWith(
          lighting: cur.lighting.copyWith(
            aoMode: (event['aoMode'] as num).toInt(),
            aoDistance: (event['aoDistance'] as num?)?.toDouble(),
            smoothedModels: event['smoothedModels'] is bool ? event['smoothedModels'] as bool : null,
            billboardModels: event['billboardModels'] is bool ? event['billboardModels'] as bool : null,
            sunShadows: event['sunShadows'] is bool ? event['sunShadows'] as bool : null,
            rimLight: event['rimLight'] is bool ? event['rimLight'] as bool : null,
          ),
        );
      }
      await saveSettings(updated);
    } catch (e) {
      _log.w('[DesmumeMetal] Failed to persist live quick-menu update: $e');
    }
  }

  static Stream<Map<String, dynamic>> get sessionEvents =>
      DesmumeMetalInternalBridge.sessionEvents;

  static bool isNintendoDsSystem(SystemModel system) {
    final folder = system.folderName.trim().toLowerCase();
    final name = system.realName.trim().toLowerCase();
    return folder == 'ds' ||
        folder == 'nds' ||
        folder == 'nintendods' ||
        folder == 'nintendo_ds' ||
        name == 'nintendo ds' ||
        name == 'nds' ||
        name == 'ds';
  }

  static Future<DesmumeMetalAvailability> availability() =>
      DesmumeMetalInternalBridge.availability();

  static Future<DesmumeMetalSettings> loadSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefSettingsJson);
      if (raw == null || raw.isEmpty) return DesmumeMetalSettings.defaults;
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return DesmumeMetalSettings.fromJson(decoded);
      }
      return DesmumeMetalSettings.defaults;
    } catch (_) {
      return DesmumeMetalSettings.defaults;
    }
  }

  static Future<void> saveSettings(DesmumeMetalSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefSettingsJson, jsonEncode(settings.toJson()));
  }

  /// True when the user has Metal 4 Native selected (default) AND
  /// `DesmumeMetalCore.framework` is bundled on this iOS build.
  /// If the user explicitly selected [NdsEngineBackend.libretro] (backup) or if
  /// the framework is not bundled, returns false so launch falls through to the
  /// existing DeSmuME Libretro core seamlessly.
  static Future<bool> shouldLaunchMetalNative(SystemModel system) async {
    if (!Platform.isIOS || !isNintendoDsSystem(system)) return false;
    final settings = await loadSettings();
    if (settings.backend != NdsEngineBackend.metalNative) return false;
    final probe = await availability();
    return probe.available;
  }

  static Future<Directory> cacheDirectory() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, 'DesmumeMetal'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Canonical DeSmuME saves folder shared with Libretro DeSmuME backup.
  static Future<Directory> savesDirectory() async {
    final base = await LibretroInternalService.savesDirectory();
    final dir = Directory(p.join(base.path, 'DeSmuME'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Canonical DeSmuME savestates folder shared with Libretro DeSmuME backup.
  static Future<Directory> statesDirectory() async {
    final base = await LibretroInternalService.statesDirectory();
    final dir = Directory(p.join(base.path, 'DeSmuME'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<Map<String, dynamic>> _readBundledIdentity() async {
    try {
      final file = File(p.join(p.dirname(Platform.resolvedExecutable), 'DesmumeMetal-native-identity.json'));
      if (!await file.exists()) return const <String, dynamic>{};
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map ? Map<String, dynamic>.from(decoded) : const <String, dynamic>{};
    } catch (_) {
      return const <String, dynamic>{};
    }
  }

  static Future<File> liveDebugLogFile() async {
    // Write to RewindBox's canonical Nintendo DS LiveDebug session log so
    // LiveDebug captures Metal 4 telemetry without collector changes.
    final dir = await DiagnosticsDirectory.directory(system: 'NintendoDS', service: 'Libretro');
    final session = File(p.join(dir.path, 'session.log'));
    final previous = File(p.join(dir.path, 'previous-session.log'));
    try {
      if (await session.exists()) {
        final len = await session.length();
        if (len > 8 * 1024 * 1024) {
          if (await previous.exists()) await previous.delete();
          await session.rename(previous.path);
        }
      }
    } catch (_) {}
    return session;
  }

  static int _firmwareLanguageForLocale(Locale locale) {
    switch (locale.languageCode.toLowerCase()) {
      case 'ja':
        return 0;
      case 'en':
        return 1;
      case 'fr':
        return 2;
      case 'de':
        return 3;
      case 'it':
        return 4;
      case 'es':
        return 5;
      default:
        return 1;
    }
  }

  static Future<({bool ok, bool pairingExpired})> _tryPrepareJit(DesmumeMetalSettings settings) async {
    if (!Platform.isIOS) return (ok: false, pairingExpired: false);
    // Only request JIT when Auto (0) or JIT (1) is selected.
    if (settings.cpuMode == 2 || settings.cpuMode == 3) {
      return (ok: false, pairingExpired: false);
    }
    try {
      await LocalDevVpnRouteService.ensureReachable();
    } catch (e) {
      _log.i('[DesmumeMetal] LocalDevVPN unavailable ($e); launching in Cached Interpreter + Metal 4 mode.');
      return (ok: false, pairingExpired: false);
    }
    if (!await PairingFileService.hasStoredPairingFile()) {
      _log.i('[DesmumeMetal] No stored pairing file; launching in Cached Interpreter + Metal 4 mode.');
      return (ok: false, pairingExpired: false);
    }
    try {
      final pairing = await PairingFileService.storedFile();
      final facts = await DesmumeMetalInternalBridge.prepareJit(
        pairingFilePath: pairing.path,
        bytes: _jitArenaBytes,
      );
      final ok = facts['success'] == true;
      final detail = '${facts['code'] ?? ''} ${facts['failure'] ?? ''} ${facts['message'] ?? ''}';
      _log.i(
        '[DesmumeMetal] AArch64 64 MiB JIT prepare: success=$ok mode=${facts['mode']} '
        'code=${facts['code'] ?? ''} helper=${facts['helperConnected']} '
        'attached=${facts['pidAttached']} prepared=${facts['prepared']} '
        'probe=${facts['executableProbe']} nonce=${facts['nonceProbe']} '
        'detached=${facts['detached']} completed=${facts['helperCompleted']} '
        'released=${facts['debuggerReleased']} capacity=${facts['capacity']} '
        'ms=${facts['elapsedMs']} ${facts['failure'] ?? ''} ${facts['message'] ?? ''}',
      );
      final expired =
          !ok &&
          LaunchPrerequisites.classifyPostRouteFailure(detail) ==
              LaunchPrerequisite.pairingFileExpired;
      return (ok: ok, pairingExpired: expired);
    } catch (e) {
      _log.w('[DesmumeMetal] JIT prepare exception ($e); continuing in Cached Interpreter mode.');
      final expired =
          LaunchPrerequisites.classifyPostRouteFailure('$e') ==
              LaunchPrerequisite.pairingFileExpired;
      return (ok: false, pairingExpired: expired);
    }
  }

  static Future<DesmumeMetalLaunchOutcome> launch({
    required SystemModel system,
    required GameModel game,
    required Locale locale,
  }) async {
    final originalRomPath = (game.romPath ?? '').trim();
    if (originalRomPath.isEmpty || !await File(originalRomPath).exists()) {
      return DesmumeMetalLaunchOutcome.failure(
        errorCode: 'ROM_MISSING',
        errorMessage: 'Fichier de jeu Nintendo DS introuvable.',
        technicalDetails: originalRomPath,
      );
    }

    // Native DesmumeMetalCore extracts .zip archives directly in streaming C++ zlib
    // (~150 ms, <512 KiB RAM, single-ROM reuse cache). Extract .7z archives here via
    // ArchiveService so both .zip and .7z Nintendo DS ROMs launch seamlessly.
    String effectiveRomPath = originalRomPath;
    bool extracted7z = false;
    if (p.extension(originalRomPath).toLowerCase() == '.7z') {
      final extracted = await ArchiveService.extractRom(
        originalRomPath,
        system.folderName,
      );
      if (extracted == null || !await File(extracted).exists()) {
        return DesmumeMetalLaunchOutcome.failure(
          errorCode: 'ARCHIVE_EXTRACT_FAILED',
          errorMessage: 'Impossible d\'extraire l\'archive 7z Nintendo DS.',
          technicalDetails: originalRomPath,
        );
      }
      effectiveRomPath = extracted;
      extracted7z = true;
    }

    _ensureLiveConfigPersistence();
    final settings = await loadSettings();
    final sysDir = await LibretroInternalService.systemDirectory();
    final savesDir = await savesDirectory();
    final statesDir = await statesDirectory();
    final cacheDir = await cacheDirectory();
    final cheatsDir = await LibretroInternalService.cheatsDirectory();
    final skinsDir = await LibretroInternalService.skinsDirectory();
    final frontendDir = await LibretroInternalService.frontendDirectory();
    final logFile = await liveDebugLogFile();
    final identity = await _readBundledIdentity();

    final raLaunch = await RetroAchievementsSessionService.shared.prepareLaunch(
      engine: 'desmume_metal',
      system: 'ds',
      core: 'desmume_metal',
      language: locale.toLanguageTag(),
      contentPath: originalRomPath,
    );
    String? raGameHash;
    if (raLaunch['enabled'] == true) {
      const int kRaConsoleNintendoDs = 18;
      try {
        final rec = await RetroAchievementsHashService.identityStore.rom(originalRomPath);
        if (rec != null &&
            rec.hash != null &&
            rec.hash!.isNotEmpty &&
            rec.algorithm >= RetroAchievementsNativeHash.algorithm) {
          raGameHash = rec.hash;
        }
      } catch (_) {}
      final isZip = effectiveRomPath.toLowerCase().endsWith('.zip');
      if ((raGameHash == null || raGameHash.isEmpty) &&
          !isZip &&
          RetroAchievementsNativeHash.available) {
        try {
          raGameHash = await RetroAchievementsNativeHash.hash(
            p.normalize(effectiveRomPath),
            kRaConsoleNintendoDs,
          ).timeout(const Duration(seconds: 6), onTimeout: () => null);
          if (raGameHash != null && raGameHash.isNotEmpty) {
            try {
              await RetroAchievementsHashService.identityStore.saveHash(
                originalRomPath,
                raGameHash,
                consoleId: kRaConsoleNintendoDs,
                algorithm: RetroAchievementsNativeHash.algorithm,
              );
            } catch (_) {}
          }
        } catch (e) {
          _log.w('[DesmumeMetal] RA native hash failed ($e); native rcheevos will identify file.');
        }
      }
    }

    final jitResult = await _tryPrepareJit(settings);
    final jitPrepared = jitResult.ok;

    final gameKey = 'nds/${p.basename(originalRomPath)}';
    final presetOn = settings.rewindBoxPresetEnabled;
    final effectiveLighting =
        presetOn ? DesmumeMetalLightingSettings.presetDefaults : DesmumeMetalLightingSettings.off;
    final effectiveTexFilter = presetOn ? 2 : 3;
    final graphicsPayload = <String, Object?>{
      ...settings.toJson(),
      // Internal lighting & visual theme are always auto-orchestrated by Game ID / Theme in the engine.
      'visualTheme': 0,
      'textureFilterMode': effectiveTexFilter,
      'aoMode': effectiveLighting.aoMode,
      'aoDistance': effectiveLighting.aoDistance,
      'smoothedModels': effectiveLighting.smoothedModels,
      'billboardModels': effectiveLighting.billboardModels,
      'sunShadows': effectiveLighting.sunShadows,
      'rimLight': effectiveLighting.rimLight,
      'hasPerGameLightingOverride': false,
      'firmwareLanguage': _firmwareLanguageForLocale(locale),
    };

    try {
      final utcNow = DateTime.now().toUtc().toIso8601String();
      final header =
          '$utcNow [desmume-metal] identity engine=DesmumeMetalCore '
          'renderer=${settings.rendererMode == 0 ? 'metal' : 'software'} '
          'run=${identity['run'] ?? 'unknown'} artifact=${identity['artifact'] ?? 'unknown'} '
          'fingerprint=${identity['packagedFingerprint'] ?? 'unknown'} '
          'source=${identity['source'] ?? identity['sourceRevision'] ?? 'unknown'} '
          'scale=${settings.resolutionScale}x metalfx=${settings.metalfxSpatial} '
          'fi=${settings.frameInterpMode} target_hz=${settings.frameInterpTargetHz} '
          'shadow=${settings.shadowMode} smaa=${settings.smaaPreset} filter=${settings.postFilter} '
          'texf=$effectiveTexFilter theme=auto '
          'jit_prepared=$jitPrepared rom=${p.basename(originalRomPath)}\n';
      await logFile.writeAsString(header, mode: FileMode.append, flush: true);
    } catch (_) {}

    final sessionId = 'dm-${DateTime.now().millisecondsSinceEpoch}';
    final title = game.name.trim().isNotEmpty
        ? game.name.trim()
        : p.basenameWithoutExtension(originalRomPath);

    try {
      final res = await DesmumeMetalInternalBridge.launch(<String, Object?>{
        ...raLaunch,
        if (raGameHash != null && raGameHash.isNotEmpty) 'raGameHash': raGameHash,
        'romPath': p.normalize(effectiveRomPath),
        'contentName': p.basenameWithoutExtension(originalRomPath),
        'gameKey': 'nds/${p.basename(originalRomPath)}',
        'systemDir': sysDir.path,
        'savesDir': savesDir.path,
        'statesDir': statesDir.path,
        'cacheDir': cacheDir.path,
        'cheatsDir': cheatsDir.path,
        'skinsDir': skinsDir.path,
        'frontendDir': frontendDir.path,
        'logPath': logFile.path,
        'sessionId': sessionId,
        'title': title,
        'locale': locale.toLanguageTag(),
        'graphics': graphicsPayload,
      });

      if (res['success'] == true) {
        if (extracted7z) {
          StreamSubscription<Map<String, dynamic>>? cleanupSub;
          cleanupSub = DesmumeMetalInternalBridge.sessionEvents.listen((event) {
            if (event['event'] == 'sessionEnded') {
              unawaited(ArchiveService.cleanupTempFolder(system.folderName, originalRomPath));
              unawaited(cleanupSub?.cancel());
            }
          });
        }
        final jitActive = res['jitReady'] == true || res['jitActive'] == true || jitPrepared;
        final ver = res['coreVersion']?.toString() ?? 'DesmumeMetalCore';
        _log.i(
          '[DesmumeMetal] Session running: $ver engine=DesmumeMetalCore '
          'fingerprint=${identity['packagedFingerprint'] ?? 'unknown'} '
          'scale=${settings.resolutionScale}x metalfx=${settings.metalfxSpatial} '
          'fi=${settings.frameInterpMode} jit=$jitActive',
        );
        return DesmumeMetalLaunchOutcome.ok(
          jitActive: jitActive,
          resolutionScale: settings.resolutionScale,
          coreVersion: ver,
          jitPairingExpired: jitResult.pairingExpired,
        );
      }

      await RetroAchievementsSessionService.shared.finishLaunch(raLaunch);
      if (extracted7z) {
        unawaited(ArchiveService.cleanupTempFolder(system.folderName, originalRomPath));
      }
      // Keep any ready 64 MiB W^X JIT arena mapped for instant reuse on subsequent launches.
      final code = res['code']?.toString() ?? 'LAUNCH_FAILED';
      final msg = res['message']?.toString() ?? 'Échec du démarrage DeSmuME Metal 4.';
      _log.e('[DesmumeMetal] Launch failed ($code): $msg');
      return DesmumeMetalLaunchOutcome.failure(
        errorCode: code,
        errorMessage: msg,
        technicalDetails: 'DesmumeMetal ($code): $msg',
      );
    } catch (e) {
      await RetroAchievementsSessionService.shared.finishLaunch(raLaunch);
      if (extracted7z) {
        unawaited(ArchiveService.cleanupTempFolder(system.folderName, originalRomPath));
      }
      _log.e('[DesmumeMetal] Launch exception: $e');
      return DesmumeMetalLaunchOutcome.failure(
        errorCode: 'EXCEPTION',
        errorMessage: 'Erreur inattendue lors du lancement DeSmuME Metal 4.',
        technicalDetails: e.toString(),
      );
    }
  }
}
