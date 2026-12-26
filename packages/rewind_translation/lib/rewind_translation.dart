import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Display presentation mode for real-time translated game text.
enum RewindTranslationDisplayStyle {
  overlay,
  subtitles;

  static RewindTranslationDisplayStyle fromWire(String? value) {
    return value == 'subtitles'
        ? RewindTranslationDisplayStyle.subtitles
        : RewindTranslationDisplayStyle.overlay;
  }
}

/// Persistent settings for RewindBox real-time game translation (global or per-game).
@immutable
class RewindTranslationSettings {
  const RewindTranslationSettings({
    this.enabled = false,
    this.sourceLanguage = 'auto',
    this.targetLanguage = 'fr',
    this.continuousMode = true,
    this.displayStyle = RewindTranslationDisplayStyle.overlay,
    this.backdropOpacity = 0.78,
    this.textScale = 1.0,
    this.showQuickTranslateButton = true,
    this.isPerGameOverride = false,
  });

  final bool enabled;
  final String sourceLanguage;
  final String targetLanguage;
  final bool continuousMode;
  final RewindTranslationDisplayStyle displayStyle;
  final double backdropOpacity;
  final double textScale;
  final bool showQuickTranslateButton;
  final bool isPerGameOverride;

  factory RewindTranslationSettings.fromMap(Map<Object?, Object?> map) {
    double readDouble(String key, double fallback) {
      final raw = map[key];
      if (raw is num) return raw.toDouble();
      return fallback;
    }

    return RewindTranslationSettings(
      enabled: map['enabled'] == true,
      sourceLanguage: (map['sourceLanguage'] as String?) ?? 'auto',
      targetLanguage: (map['targetLanguage'] as String?) ?? 'fr',
      continuousMode: map['continuousMode'] != false,
      displayStyle: RewindTranslationDisplayStyle.fromWire(
        map['displayStyle'] as String?,
      ),
      backdropOpacity: readDouble('backdropOpacity', 0.78).clamp(0.25, 1.0),
      textScale: readDouble('textScale', 1.0).clamp(0.75, 1.5),
      showQuickTranslateButton: map['showQuickTranslateButton'] != false,
      isPerGameOverride: map['isPerGameOverride'] == true,
    );
  }

  Map<String, Object?> toMap() => <String, Object?>{
        'enabled': enabled,
        'sourceLanguage': sourceLanguage,
        'targetLanguage': targetLanguage,
        'continuousMode': continuousMode,
        'displayStyle': displayStyle.name,
        'backdropOpacity': backdropOpacity.clamp(0.25, 1.0),
        'textScale': textScale.clamp(0.75, 1.5),
        'showQuickTranslateButton': showQuickTranslateButton,
      };

  RewindTranslationSettings copyWith({
    bool? enabled,
    String? sourceLanguage,
    String? targetLanguage,
    bool? continuousMode,
    RewindTranslationDisplayStyle? displayStyle,
    double? backdropOpacity,
    double? textScale,
    bool? showQuickTranslateButton,
    bool? isPerGameOverride,
  }) {
    return RewindTranslationSettings(
      enabled: enabled ?? this.enabled,
      sourceLanguage: sourceLanguage ?? this.sourceLanguage,
      targetLanguage: targetLanguage ?? this.targetLanguage,
      continuousMode: continuousMode ?? this.continuousMode,
      displayStyle: displayStyle ?? this.displayStyle,
      backdropOpacity: backdropOpacity ?? this.backdropOpacity,
      textScale: textScale ?? this.textScale,
      showQuickTranslateButton:
          showQuickTranslateButton ?? this.showQuickTranslateButton,
      isPerGameOverride: isPerGameOverride ?? this.isPerGameOverride,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is RewindTranslationSettings &&
      enabled == other.enabled &&
      sourceLanguage == other.sourceLanguage &&
      targetLanguage == other.targetLanguage &&
      continuousMode == other.continuousMode &&
      displayStyle == other.displayStyle &&
      backdropOpacity == other.backdropOpacity &&
      textScale == other.textScale &&
      showQuickTranslateButton == other.showQuickTranslateButton &&
      isPerGameOverride == other.isPerGameOverride;

  @override
  int get hashCode => Object.hash(
        enabled,
        sourceLanguage,
        targetLanguage,
        continuousMode,
        displayStyle,
        backdropOpacity,
        textScale,
        showQuickTranslateButton,
        isPerGameOverride,
      );
}

/// Availability status of an on-device Apple Translation language pair.
enum RewindTranslationModelStatus {
  installed,
  supported,
  unsupported,
  unknown;

  static RewindTranslationModelStatus fromWire(String? value) {
    switch (value) {
      case 'installed':
        return RewindTranslationModelStatus.installed;
      case 'supported':
        return RewindTranslationModelStatus.supported;
      case 'unsupported':
        return RewindTranslationModelStatus.unsupported;
      default:
        return RewindTranslationModelStatus.unknown;
    }
  }
}

/// Flutter bridge to the centralized native `rewind_translation` module.
///
/// The real-time OCR, Apple Translation pipeline, and in-game overlay run
/// natively inside `packages/rewind_translation` for every emulation engine.
/// This Dart facade exposes settings management, language model readiness,
/// pre-download (`prepareTranslation`), locale mirroring, and cache clearing.
class RewindTranslationClient {
  RewindTranslationClient({MethodChannel? channel, bool? supported})
      : _channel = channel ?? const MethodChannel('rewindbox/rewind_translation'),
        _supported = supported ??
            (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS);

  static final RewindTranslationClient shared = RewindTranslationClient();

  final MethodChannel _channel;
  final bool _supported;

  bool get isSupported => _supported;

  Future<void> setAppLocale(String locale) async {
    if (!_supported) return;
    try {
      await _channel.invokeMethod<void>('setAppLocale', <String, Object?>{
        'locale': locale,
      });
    } on MissingPluginException {
      // Ignored on hosts without native plugin registration.
    } on PlatformException {
      // Non-fatal.
    }
  }

  Future<RewindTranslationSettings> getSettings({String? gameId}) async {
    if (!_supported) return const RewindTranslationSettings();
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'getSettings',
        <String, Object?>{'gameId': gameId},
      );
      if (raw == null) return const RewindTranslationSettings();
      return RewindTranslationSettings.fromMap(raw);
    } on MissingPluginException {
      return const RewindTranslationSettings();
    } on PlatformException {
      return const RewindTranslationSettings();
    }
  }

  Future<bool> saveSettings(
    RewindTranslationSettings settings, {
    String? gameId,
  }) async {
    if (!_supported) return false;
    try {
      final result = await _channel.invokeMethod<bool>(
        'saveSettings',
        <String, Object?>{
          'gameId': gameId,
          'settings': settings.toMap(),
        },
      );
      return result == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> resetGameSettings(String gameId) async {
    if (!_supported) return false;
    try {
      final result = await _channel.invokeMethod<bool>(
        'resetGameSettings',
        <String, Object?>{'gameId': gameId},
      );
      return result == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<RewindTranslationModelStatus> checkLanguageAvailability({
    required String sourceLanguage,
    required String targetLanguage,
  }) async {
    if (!_supported) return RewindTranslationModelStatus.unknown;
    try {
      final raw = await _channel.invokeMethod<String>(
        'checkLanguageAvailability',
        <String, Object?>{
          'sourceLanguage': sourceLanguage,
          'targetLanguage': targetLanguage,
        },
      );
      return RewindTranslationModelStatus.fromWire(raw);
    } on MissingPluginException {
      return RewindTranslationModelStatus.unknown;
    } on PlatformException {
      return RewindTranslationModelStatus.unknown;
    }
  }

  Future<bool> prepareLanguageModel({
    required String sourceLanguage,
    required String targetLanguage,
  }) async {
    if (!_supported) return false;
    try {
      final result = await _channel.invokeMethod<bool>(
        'prepareLanguageModel',
        <String, Object?>{
          'sourceLanguage': sourceLanguage,
          'targetLanguage': targetLanguage,
        },
      );
      return result == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<List<String>> supportedLanguages() async {
    if (!_supported) return const <String>[];
    try {
      final result = await _channel.invokeListMethod<String>(
        'supportedLanguages',
      );
      return result ?? const <String>[];
    } on MissingPluginException {
      return const <String>[];
    } on PlatformException {
      return const <String>[];
    }
  }

  Future<void> clearCache() async {
    if (!_supported) return;
    try {
      await _channel.invokeMethod<void>('clearCache');
    } on MissingPluginException {
      // Ignored.
    } on PlatformException {
      // Ignored.
    }
  }

  /// Optionally relieves free malloc pages and returns the current iOS process
  /// memory ledger (`TASK_VM_INFO` + `os_proc_available_memory`). Returns `null`
  /// on unsupported platforms or when the native plugin is unavailable.
  Future<HostProcessMemorySnapshot?> relieveAndSnapshotHostMemory({
    bool relieve = true,
  }) async {
    if (!_supported) return null;
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'relieveAndSnapshotHostMemory',
        <String, Object?>{'relieve': relieve},
      );
      if (raw == null) return null;
      return HostProcessMemorySnapshot.fromMap(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}

/// Snapshot of the current host process memory accounting on iOS.
@immutable
class HostProcessMemorySnapshot {
  const HostProcessMemorySnapshot({
    required this.footprintBytes,
    required this.residentBytes,
    required this.compressedBytes,
    required this.availableBytes,
    required this.physicalMemoryBytes,
    required this.mallocReliefBytes,
  });

  final int footprintBytes;
  final int residentBytes;
  final int compressedBytes;
  final int availableBytes;
  final int physicalMemoryBytes;
  final int mallocReliefBytes;

  double get footprintMiB => footprintBytes / (1024.0 * 1024.0);
  double get compressedMiB => compressedBytes / (1024.0 * 1024.0);
  double get availableMiB => availableBytes / (1024.0 * 1024.0);
  double get physicalMemoryMiB => physicalMemoryBytes / (1024.0 * 1024.0);

  factory HostProcessMemorySnapshot.fromMap(Map<Object?, Object?> map) {
    int readInt(String key) {
      final raw = map[key];
      if (raw is int) return raw;
      if (raw is num) return raw.toInt();
      return 0;
    }

    return HostProcessMemorySnapshot(
      footprintBytes: readInt('footprintBytes'),
      residentBytes: readInt('residentBytes'),
      compressedBytes: readInt('compressedBytes'),
      availableBytes: readInt('availableBytes'),
      physicalMemoryBytes: readInt('physicalMemoryBytes'),
      mallocReliefBytes: readInt('mallocReliefBytes'),
    );
  }
}
