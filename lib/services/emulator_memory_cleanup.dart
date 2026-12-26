import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:rewind_translation/rewind_translation.dart';

import '../l10n/memory_safety_locale.dart';
import 'logger_service.dart';

/// Result category of the last-resort pre-launch memory and quarantine check.
enum PreLaunchMemoryRisk {
  ok,
  highResidualMemory,
  lowHeadroom,
  engineQuarantined,
}

/// Deterministic assessment returned by [EmulatorMemoryCleanup.assess].
@immutable
class PreLaunchMemoryAssessment {
  const PreLaunchMemoryAssessment({
    required this.risk,
    this.snapshot,
    this.quarantinedConsole,
  });

  final PreLaunchMemoryRisk risk;
  final HostProcessMemorySnapshot? snapshot;
  final String? quarantinedConsole;

  bool get shouldWarn => risk != PreLaunchMemoryRisk.ok;
}

/// Releases process-wide Flutter frontend image caches on emulator launch and
/// session teardown, and provides a last-resort pre-launch safety net when a
/// previous engine leaves high residual memory or fails to shut down cleanly.
abstract final class EmulatorMemoryCleanup {
  static const int _kMiB = 1024 * 1024;
  static const int _kHeavyLowHeadroomBytes = 1400 * _kMiB;
  static const int _kLightHighFootprintBytes = 2800 * _kMiB;
  static const int _kLightLowHeadroomBytes = 900 * _kMiB;

  static const Set<String> _heavySystems = <String>{
    'switch',
    'switch2',
    'ps3',
    'xbox360',
    'n3ds',
    '3ds',
    'ps2',
    'gc',
    'gamecube',
    'wii',
  };

  static String? _quarantinedConsole;

  @visibleForTesting
  static void Function(String stage)? debugOnRelease;

  @visibleForTesting
  static Future<HostProcessMemorySnapshot?> Function({bool relieve})?
  debugSnapshotProvider;

  @visibleForTesting
  static bool? debugForceIosOverride;

  static bool get hasQuarantinedEngine => _quarantinedConsole != null;
  static String? get quarantinedConsole => _quarantinedConsole;

  static void markEngineQuarantined(String consoleFolder) {
    _quarantinedConsole = consoleFolder.toLowerCase();
  }

  @visibleForTesting
  static void resetForTesting() {
    _quarantinedConsole = null;
    debugOnRelease = null;
    debugSnapshotProvider = null;
    debugForceIosOverride = null;
  }

  static void releaseFrontendCaches({required String stage}) {
    debugOnRelease?.call(stage);
    try {
      final cache = PaintingBinding.instance.imageCache;
      cache.clear();
      cache.clearLiveImages();
    } on FlutterError {
      // No Flutter binding initialized (e.g. pure-Dart unit test).
    }
  }

  static bool isHeavyMemorySystem(String folderName) =>
      _heavySystems.contains(folderName.toLowerCase());

  static PreLaunchMemoryAssessment assess(
    HostProcessMemorySnapshot snapshot, {
    required String systemFolderName,
  }) {
    if (isHeavyMemorySystem(systemFolderName)) {
      final int threshold = snapshot.physicalMemoryBytes > 0
          ? (snapshot.physicalMemoryBytes * 0.30).round().clamp(
              1400 * _kMiB,
              2200 * _kMiB,
            )
          : 2200 * _kMiB;
      if (snapshot.footprintBytes >= threshold) {
        return PreLaunchMemoryAssessment(
          risk: PreLaunchMemoryRisk.highResidualMemory,
          snapshot: snapshot,
        );
      }
      if (snapshot.availableBytes > 0 &&
          snapshot.availableBytes <= _kHeavyLowHeadroomBytes) {
        return PreLaunchMemoryAssessment(
          risk: PreLaunchMemoryRisk.lowHeadroom,
          snapshot: snapshot,
        );
      }
      return PreLaunchMemoryAssessment(
        risk: PreLaunchMemoryRisk.ok,
        snapshot: snapshot,
      );
    }

    if (snapshot.footprintBytes >= _kLightHighFootprintBytes) {
      return PreLaunchMemoryAssessment(
        risk: PreLaunchMemoryRisk.highResidualMemory,
        snapshot: snapshot,
      );
    }
    if (snapshot.availableBytes > 0 &&
        snapshot.availableBytes <= _kLightLowHeadroomBytes) {
      return PreLaunchMemoryAssessment(
        risk: PreLaunchMemoryRisk.lowHeadroom,
        snapshot: snapshot,
      );
    }
    return PreLaunchMemoryAssessment(
      risk: PreLaunchMemoryRisk.ok,
      snapshot: snapshot,
    );
  }

  /// Last-resort pre-launch check on iOS. Never blocks silently: when a
  /// previous session is quarantined or residual memory is dangerously high,
  /// asks the user to confirm cancelling (recommended) or launching anyway.
  static Future<bool> confirmPreLaunchMemorySafety(
    BuildContext context, {
    required String systemFolderName,
  }) async {
    final isIos = debugForceIosOverride ?? Platform.isIOS;
    if (!isIos) return true;

    if (hasQuarantinedEngine) {
      LoggerService.instance.w(
        'MemorySafety: warning before $systemFolderName launch '
        '(risk=engineQuarantined, source=$_quarantinedConsole)',
      );
      if (!context.mounted) return false;
      final choice = await _showSafetyDialog(
        context,
        risk: PreLaunchMemoryRisk.engineQuarantined,
        snapshot: null,
      );
      LoggerService.instance.w(
        'MemorySafety: user chose ${choice ? "override_launch" : "cancelled"} '
        'for $systemFolderName (risk=engineQuarantined)',
      );
      return choice;
    }

    final snapshot =
        await (debugSnapshotProvider ??
            RewindTranslationClient.shared.relieveAndSnapshotHostMemory)(
          relieve: true,
        );
    if (snapshot == null) return true;

    final assessment = assess(snapshot, systemFolderName: systemFolderName);
    if (!assessment.shouldWarn) return true;

    LoggerService.instance.w(
      'MemorySafety: warning before $systemFolderName launch '
      '(risk=${assessment.risk.name}, '
      'footprint=${snapshot.footprintMiB.toStringAsFixed(1)}MiB, '
      'compressed=${snapshot.compressedMiB.toStringAsFixed(1)}MiB, '
      'available=${snapshot.availableMiB.toStringAsFixed(1)}MiB)',
    );
    if (!context.mounted) return false;
    final choice = await _showSafetyDialog(
      context,
      risk: assessment.risk,
      snapshot: snapshot,
    );
    LoggerService.instance.w(
      'MemorySafety: user chose ${choice ? "override_launch" : "cancelled"} '
      'for $systemFolderName (risk=${assessment.risk.name})',
    );
    return choice;
  }

  static Future<bool> _showSafetyDialog(
    BuildContext context, {
    required PreLaunchMemoryRisk risk,
    required HostProcessMemorySnapshot? snapshot,
  }) async {
    final locale = Localizations.localeOf(context);
    final isQuarantined = risk == PreLaunchMemoryRisk.engineQuarantined;
    final title = MemorySafetyLocale.text(
      locale,
      isQuarantined ? 'quarantinedTitle' : 'highMemoryTitle',
    );
    final body = isQuarantined
        ? MemorySafetyLocale.text(locale, 'quarantinedBody')
        : MemorySafetyLocale.text(
            locale,
            'highMemoryBody',
            usedGb: ((snapshot?.footprintBytes ?? 0) / (1024 * 1024 * 1024))
                .toStringAsFixed(1),
            availGb: ((snapshot?.availableBytes ?? 0) / (1024 * 1024 * 1024))
                .toStringAsFixed(1),
          );
    final cancelLabel = MemorySafetyLocale.text(locale, 'cancelRecommended');
    final launchLabel = MemorySafetyLocale.text(locale, 'launchAnyway');

    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (BuildContext dialogContext) {
        return Focus(
          autofocus: true,
          onKeyEvent: (node, event) {
            if (event is KeyDownEvent &&
                (event.logicalKey == LogicalKeyboardKey.escape ||
                    event.logicalKey == LogicalKeyboardKey.backspace)) {
              Navigator.of(dialogContext).pop(false);
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: AlertDialog(
            backgroundColor: Colors.grey[900],
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(
                color: Colors.amber.withValues(alpha: 0.6),
                width: 1.5,
              ),
            ),
            title: Row(
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  color: Colors.amber[400],
                  size: 28,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(color: Colors.white, fontSize: 18),
                  ),
                ),
              ],
            ),
            content: Text(
              body,
              style: TextStyle(color: Colors.grey[200], fontSize: 14, height: 1.4),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text(
                  launchLabel,
                  style: TextStyle(color: Colors.grey[400]),
                ),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.amber[700],
                  foregroundColor: Colors.black,
                ),
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: Text(cancelLabel),
              ),
            ],
          ),
        );
      },
    );
    return result == true;
  }
}
