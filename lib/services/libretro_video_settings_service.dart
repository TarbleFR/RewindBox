import 'dart:io';

import 'package:flutter/services.dart';
import 'package:libretro_internal_bridge/libretro_internal_bridge.dart';

import 'libretro_internal_service.dart';

/// Immutable Metal 4 / OLED HDR / GBA color / upscaling / Frame Interpolation
/// settings persisted per console (with per-game overrides in the native menu)
/// inside `LibretroFrontendStore`.
class LibretroVideoSettings {
  const LibretroVideoSettings({
    this.hdrEnabled = false,
    this.colorProfile = 'off',
    this.gamma = 1.0,
    this.contrast = 1.0,
    this.saturation = 1.0,
    this.hdrPaperWhite = 200.0,
    this.hdrPeakNits = 1000.0,
    this.upscaleMode = 'standard',
    this.frameInterp = 'off',
    this.frameInterpTargetHz = 120,
    this.frameInterpFlickerGuard = true,
    this.gbaRenderScale = 'screen',
  });

  static const LibretroVideoSettings defaults = LibretroVideoSettings();

  static const String keyHdrEnabled = 'video.hdrEnabled';
  static const String keyColorProfile = 'video.colorProfile';
  static const String keyGamma = 'video.gamma';
  static const String keyContrast = 'video.contrast';
  static const String keySaturation = 'video.saturation';
  static const String keyHdrPaperWhite = 'video.hdrPaperWhite';
  static const String keyHdrPeakNits = 'video.hdrPeakNits';
  static const String keyUpscaleMode = 'video.upscaleMode';
  static const String keyFrameInterp = 'video.frameInterp';
  static const String keyFrameInterpTargetHz = 'video.frameInterpTargetHz';
  static const String keyFrameInterpFlickerGuard = 'video.frameInterpFlickerGuard';
  static const String keyGbaRenderScale = 'video.gbaRenderScale';

  static const List<String> allKeys = <String>[
    keyHdrEnabled,
    keyColorProfile,
    keyGamma,
    keyContrast,
    keySaturation,
    keyHdrPaperWhite,
    keyHdrPeakNits,
    keyUpscaleMode,
    keyFrameInterp,
    keyFrameInterpTargetHz,
    keyFrameInterpFlickerGuard,
    keyGbaRenderScale,
  ];

  /// Video keys exposed to every Libretro console (HDR/EDR, MetalFX Spatial
  /// and ProMotion Frame Interpolation). Color profiles, grading sliders, 2D
  /// pixel-art filters and render scale belong exclusively to GBA.
  static const Set<String> sharedKeys = <String>{
    keyHdrEnabled,
    keyHdrPaperWhite,
    keyHdrPeakNits,
    keyUpscaleMode,
    keyFrameInterp,
    keyFrameInterpTargetHz,
    keyFrameInterpFlickerGuard,
  };

  static bool isGbaConsole(String console) => console == 'gba';

  static const Set<String> validColorProfiles = <String>{
    'off',
    'gba_lcd',
    'gba_oled',
    'handheld_warm',
  };

  static const Set<String> validUpscaleModes = <String>{
    'standard',
    'sharp_2d',
    'hd_2d',
    'metalfx',
  };

  static const Set<String> validFrameInterpModes = <String>{
    'off',
    'auto',
    'metalfx',
    'videotoolbox',
  };

  static const List<String> gbaRenderScaleOrder = <String>[
    '1',
    '2',
    '3',
    '4',
    '6',
    '8',
    'screen',
  ];

  static const Set<String> validGbaRenderScales = <String>{
    '1',
    '2',
    '3',
    '4',
    '6',
    '8',
    'screen',
  };

  final bool hdrEnabled;
  final String colorProfile;
  final double gamma;
  final double contrast;
  final double saturation;
  final double hdrPaperWhite;
  final double hdrPeakNits;
  final String upscaleMode;
  final String frameInterp;
  final int frameInterpTargetHz;
  final bool frameInterpFlickerGuard;
  final String gbaRenderScale;

  factory LibretroVideoSettings.fromMap(Map<Object?, Object?>? map) {
    if (map == null) return defaults;
    double readDouble(String key, double fallback, double min, double max) {
      final raw = map[key];
      final v = raw is num ? raw.toDouble() : fallback;
      if (!v.isFinite) return fallback;
      return v.clamp(min, max).toDouble();
    }

    String readEnum(String key, Set<String> allowed, String fallback) {
      final raw = map[key];
      return raw is String && allowed.contains(raw) ? raw : fallback;
    }

    final paper = readDouble(keyHdrPaperWhite, 200.0, 100.0, 400.0);
    final peak = readDouble(keyHdrPeakNits, 1000.0, paper, 1600.0);
    final rawHz = map[keyFrameInterpTargetHz];
    final hz = (rawHz is num && rawHz.toInt() < 100) ? 60 : 120;

    return LibretroVideoSettings(
      hdrEnabled: map[keyHdrEnabled] is bool ? map[keyHdrEnabled]! as bool : false,
      colorProfile: readEnum(keyColorProfile, validColorProfiles, 'off'),
      gamma: readDouble(keyGamma, 1.0, 0.70, 1.50),
      contrast: readDouble(keyContrast, 1.0, 0.75, 1.35),
      saturation: readDouble(keySaturation, 1.0, 0.50, 1.50),
      hdrPaperWhite: paper,
      hdrPeakNits: peak,
      upscaleMode: readEnum(keyUpscaleMode, validUpscaleModes, 'standard'),
      frameInterp: readEnum(keyFrameInterp, validFrameInterpModes, 'off'),
      frameInterpTargetHz: hz,
      frameInterpFlickerGuard:
          map[keyFrameInterpFlickerGuard] is bool ? map[keyFrameInterpFlickerGuard]! as bool : true,
      gbaRenderScale: readEnum(keyGbaRenderScale, validGbaRenderScales, 'screen'),
    );
  }

  LibretroVideoSettings sanitizeForConsole(String console) {
    if (isGbaConsole(console)) return this;
    return copyWith(
      colorProfile: 'off',
      gamma: 1.0,
      contrast: 1.0,
      saturation: 1.0,
      upscaleMode: upscaleMode == 'metalfx' ? 'metalfx' : 'standard',
      gbaRenderScale: 'screen',
    );
  }

  LibretroVideoSettings copyWith({
    bool? hdrEnabled,
    String? colorProfile,
    double? gamma,
    double? contrast,
    double? saturation,
    double? hdrPaperWhite,
    double? hdrPeakNits,
    String? upscaleMode,
    String? frameInterp,
    int? frameInterpTargetHz,
    bool? frameInterpFlickerGuard,
    String? gbaRenderScale,
  }) {
    final nextPaper = (hdrPaperWhite ?? this.hdrPaperWhite).clamp(100.0, 400.0).toDouble();
    final nextPeak = (hdrPeakNits ?? this.hdrPeakNits).clamp(nextPaper, 1600.0).toDouble();
    return LibretroVideoSettings(
      hdrEnabled: hdrEnabled ?? this.hdrEnabled,
      colorProfile: colorProfile ?? this.colorProfile,
      gamma: (gamma ?? this.gamma).clamp(0.70, 1.50).toDouble(),
      contrast: (contrast ?? this.contrast).clamp(0.75, 1.35).toDouble(),
      saturation: (saturation ?? this.saturation).clamp(0.50, 1.50).toDouble(),
      hdrPaperWhite: nextPaper,
      hdrPeakNits: nextPeak,
      upscaleMode: upscaleMode ?? this.upscaleMode,
      frameInterp: frameInterp ?? this.frameInterp,
      frameInterpTargetHz: (frameInterpTargetHz ?? this.frameInterpTargetHz) < 100 ? 60 : 120,
      frameInterpFlickerGuard: frameInterpFlickerGuard ?? this.frameInterpFlickerGuard,
      gbaRenderScale: gbaRenderScale ?? this.gbaRenderScale,
    );
  }
}

/// Hardware/OS presentation capabilities reported by the native bridge.
class LibretroVideoCapabilities {
  const LibretroVideoCapabilities({
    this.metal4Supported = false,
    this.metalFXSupported = false,
    this.metalFXFrameInterpSupported = false,
    this.videoToolboxFrameInterpSupported = false,
    this.hdrSupported = false,
    this.maxRefreshRate = 60,
    this.metalDevice = '',
  });

  static const LibretroVideoCapabilities fallback = LibretroVideoCapabilities();

  final bool metal4Supported;
  final bool metalFXSupported;
  final bool metalFXFrameInterpSupported;
  final bool videoToolboxFrameInterpSupported;
  final bool hdrSupported;
  final int maxRefreshRate;
  final String metalDevice;

  bool get frameInterpSupported => metalFXFrameInterpSupported || videoToolboxFrameInterpSupported;

  factory LibretroVideoCapabilities.fromDiagnostics(Map<String, dynamic> map) {
    bool readBool(String k) => map[k] is bool ? map[k] as bool : false;
    final rawHz = map['maxRefreshRate'];
    return LibretroVideoCapabilities(
      metal4Supported: readBool('metal4Supported'),
      metalFXSupported: readBool('metalFXSupported'),
      metalFXFrameInterpSupported: readBool('metalFXFrameInterpSupported'),
      videoToolboxFrameInterpSupported: readBool('videoToolboxFrameInterpSupported'),
      hdrSupported: readBool('hdrSupported'),
      maxRefreshRate: rawHz is num ? rawHz.toInt() : 60,
      metalDevice: map['metalDevice'] is String ? map['metalDevice'] as String : '',
    );
  }
}

class LibretroVideoSettingsSnapshot {
  const LibretroVideoSettingsSnapshot({
    required this.settings,
    required this.capabilities,
    required this.gamesWithOverrides,
  });

  final LibretroVideoSettings settings;
  final LibretroVideoCapabilities capabilities;
  final int gamesWithOverrides;
}

class LibretroVideoSessionActiveException implements Exception {
  const LibretroVideoSessionActiveException();
}

/// Reads and writes console-level Metal 4 / video presentation settings via the
/// native `LibretroFrontendStore` method channel (same atomic JSON file used by
/// the in-game menu).
class LibretroVideoSettingsService {
  LibretroVideoSettingsService({
    Future<Directory> Function()? frontendDirectory,
    Future<Map<String, dynamic>> Function({required String directory, required String console})? readSnapshot,
    Future<bool> Function({
      required String directory,
      required String console,
      String? game,
      required String key,
      Object? value,
    })? writeSetting,
    Future<Map<String, dynamic>> Function()? readDiagnostics,
    Future<bool> Function()? isSessionActive,
  })  : _frontendDirectory = frontendDirectory ?? LibretroInternalService.frontendDirectory,
        _readSnapshot = readSnapshot ?? LibretroInternalBridge.frontendSettings,
        _writeSetting = writeSetting ?? LibretroInternalBridge.setFrontendSetting,
        _readDiagnostics = readDiagnostics ?? LibretroInternalBridge.diagnostics,
        _isSessionActive = isSessionActive ?? LibretroInternalBridge.isSessionActive;

  final Future<Directory> Function() _frontendDirectory;
  final Future<Map<String, dynamic>> Function({required String directory, required String console}) _readSnapshot;
  final Future<bool> Function({
    required String directory,
    required String console,
    String? game,
    required String key,
    Object? value,
  }) _writeSetting;
  final Future<Map<String, dynamic>> Function() _readDiagnostics;
  final Future<bool> Function() _isSessionActive;

  Future<LibretroVideoSettingsSnapshot> loadForConsole(String console) async {
    final dir = await _frontendDirectory();
    Map<String, dynamic> snapshot = const <String, dynamic>{};
    LibretroVideoCapabilities caps = LibretroVideoCapabilities.fallback;
    try {
      snapshot = await _readSnapshot(directory: dir.path, console: console);
    } on MissingPluginException {
      snapshot = const <String, dynamic>{};
    } on PlatformException {
      snapshot = const <String, dynamic>{};
    }
    try {
      caps = LibretroVideoCapabilities.fromDiagnostics(await _readDiagnostics());
    } on MissingPluginException {
      caps = LibretroVideoCapabilities.fallback;
    } on PlatformException {
      caps = LibretroVideoCapabilities.fallback;
    }
    final consoleMap = snapshot['console'] is Map ? snapshot['console'] as Map<Object?, Object?> : null;
    final isGba = LibretroVideoSettings.isGbaConsole(console);
    var gamesWithVideo = 0;
    final games = snapshot['games'];
    if (games is Map) {
      for (final entry in games.values) {
        if (entry is! Map) continue;
        final hasRelevantVideoKey = entry.entries.any((kv) {
          final key = kv.key;
          if (key is! String || !key.startsWith('video.')) return false;
          if (isGba) return true;
          if (!LibretroVideoSettings.sharedKeys.contains(key)) return false;
          if (key == LibretroVideoSettings.keyUpscaleMode) {
            return kv.value == 'metalfx' || kv.value == 'standard';
          }
          return true;
        });
        if (hasRelevantVideoKey) {
          gamesWithVideo++;
        }
      }
    }
    return LibretroVideoSettingsSnapshot(
      settings: LibretroVideoSettings.fromMap(consoleMap).sanitizeForConsole(console),
      capabilities: caps,
      gamesWithOverrides: gamesWithVideo,
    );
  }

  Future<bool> _guardSessionIdle() async {
    try {
      if (await _isSessionActive()) {
        throw const LibretroVideoSessionActiveException();
      }
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
    return true;
  }

  Future<bool> setValue({
    required String console,
    required String key,
    required Object? value,
  }) async {
    await _guardSessionIdle();
    final dir = await _frontendDirectory();
    try {
      return await _writeSetting(
        directory: dir.path,
        console: console,
        game: null,
        key: key,
        value: value,
      );
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> resetConsole(String console) async {
    await _guardSessionIdle();
    final dir = await _frontendDirectory();
    for (final key in LibretroVideoSettings.allKeys) {
      try {
        await _writeSetting(
          directory: dir.path,
          console: console,
          game: null,
          key: key,
          value: null,
        );
      } on MissingPluginException {
        return;
      }
    }
  }
}
