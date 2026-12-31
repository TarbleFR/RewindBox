import 'dart:async';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:hinoki_internal_bridge/hinoki_internal_bridge.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../l10n/hinoki_locale.dart';
import '../utils/vita_title_extractor.dart';
import '../utils/vita_vitamin_detector.dart';
import 'config_service.dart';
import 'emulator_memory_cleanup.dart';
import 'hinoki_jit_service.dart';
import 'hinoki_settings_service.dart';
import 'logger_service.dart';
import 'storage/storage_import_activity.dart';
import 'storage/storage_picker_copies.dart';

class HinokiLaunchOutcome {
  const HinokiLaunchOutcome.success()
    : success = true,
      error = null,
      detail = null;
  const HinokiLaunchOutcome.failure(this.error, [this.detail]) : success = false;
  final bool success;
  final String? error;
  final String? detail;
}

/// Storage, import, library sync, and launch for the embedded Hinoki (PS Vita)
/// engine. Files-visible layout:
/// - `Documents/Hinoki/Games`: `.psvita` stubs synced from installed titles
/// - `Documents/Hinoki/Vita`: PS Vita filesystem (`ux0`, `vs0`, `sa0`, saves)
/// - `Documents/Hinoki/Engine`: `config.yml`, logs, shared data
/// - `Documents/Hinoki/Frontend`: RewindBox settings JSON
/// - `Library/Caches/Hinoki`: shader & pipeline caches
abstract final class HinokiInternalService {
  static final _log = LoggerService.instance;

  static const String systemFolder = 'vita';
  static const String sessionExecutable = 'ios_hinoki_internal';
  static const String vitaminDumpErrorCode = 'vitaminDumpUnsupported';

  @visibleForTesting
  static Future<Directory> Function() documentsDirectory =
      getApplicationDocumentsDirectory;

  @visibleForTesting
  static Future<Directory> Function() cachesDirectory =
      getApplicationCacheDirectory;

  static Future<Directory> rootDirectory() async =>
      Directory(path.join((await documentsDirectory()).path, 'Hinoki'));

  static Future<Directory> _child(String name) async =>
      Directory(path.join((await rootDirectory()).path, name));

  static Future<Directory> gamesDirectory() => _child('Games');
  static Future<Directory> vitaDirectory() => _child('Vita');
  static Future<Directory> engineDirectory() => _child('Engine');
  static Future<Directory> frontendDirectory() => _child('Frontend');

  static Future<Directory> cacheDirectory() async =>
      Directory(path.join((await cachesDirectory()).path, 'Hinoki'));

  static Future<void> ensureLayout() async {
    for (final dir in <Directory>[
      await gamesDirectory(),
      await vitaDirectory(),
      await engineDirectory(),
      await frontendDirectory(),
      await cacheDirectory(),
    ]) {
      await dir.create(recursive: true);
    }
    ConfigService.linkedHinokiGameFolderPath = (await gamesDirectory()).path;
  }

  static HinokiSettingsService? _settings;
  static HinokiSettingsService get settings =>
      _settings ??= HinokiSettingsService(frontendDirectory: frontendDirectory);

  static HinokiRuntimeAvailability? _availability;
  static Future<HinokiRuntimeAvailability> availability() async =>
      _availability ??= await HinokiInternalBridge.availability(
        isIOS: defaultTargetPlatform == TargetPlatform.iOS,
      );

  static Future<bool> firmwareInstalled() async {
    await ensureLayout();
    return HinokiInternalBridge.firmwareInstalled(
      storageRoot: (await engineDirectory()).path,
      vitaRoot: (await vitaDirectory()).path,
      cacheRoot: (await cacheDirectory()).path,
    );
  }

  /// Checks whether the PS Vita font package (`PSP2UPDAT.PUP`) has extracted
  /// `sa0/data/font/pvf/ltn0.pvf` into `Documents/Hinoki/Vita`.
  static Future<bool> fontPackageInstalled() async {
    final vitaDir = await vitaDirectory();
    final ltnFont = File(
      path.join(vitaDir.path, 'sa0', 'data', 'font', 'pvf', 'ltn0.pvf'),
    );
    return ltnFont.exists();
  }

  /// Syncs installed titles inside `Documents/Hinoki/Vita/ux0/app` into
  /// `.psvita` stub entries in `Documents/Hinoki/Games` so RewindBox's scanner
  /// displays them naturally in the PS Vita playlist.
  static Future<int> syncInstalledTitles() async {
    await ensureLayout();
    final apps = await HinokiInternalBridge.installedApps(
      storageRoot: (await engineDirectory()).path,
      vitaRoot: (await vitaDirectory()).path,
      cacheRoot: (await cacheDirectory()).path,
    );
    final gamesDir = await gamesDirectory();
    var written = 0;
    for (final app in apps) {
      if (app.titleId.isEmpty) continue;
      final rawName = app.title.isEmpty ? app.titleId : app.title;
      final safeName = rawName
          .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
          .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      final effectiveName = safeName.isEmpty ? app.titleId : safeName;
      final stub = File(
        path.join(gamesDir.path, '$effectiveName [${app.titleId}].psvita'),
      );
      if (!await stub.exists() || (await stub.readAsString()).trim() != app.titleId) {
        await stub.writeAsString('${app.titleId}\n');
        written++;
      }
    }
    _log.i(
      'Hinoki syncInstalledTitles: ${apps.length} app(s), $written stub(s) updated in ${gamesDir.path}',
    );
    return written;
  }

  /// Returns true when `Documents/Hinoki/Games` already contains at least one
  /// `.psvita` stub or `.vpk` package on disk (pure filesystem check, no core load).
  static Future<bool> hasDiskGameEntries() async {
    final dir = await gamesDirectory();
    if (!await dir.exists()) return false;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File) {
        final lower = entity.path.toLowerCase();
        if (lower.endsWith('.psvita') || lower.endsWith('.vpk')) {
          return true;
        }
      }
    }
    return false;
  }

  static Future<HinokiInstallResult?> installFirmware() =>
      StorageImportActivity.run(() async {
        await ensureLayout();
        final picked = await FilePicker.pickFiles(
          allowMultiple: true,
          type: FileType.custom,
          allowedExtensions: const <String>['pup', 'PUP'],
          withData: false,
          lockParentWindow: true,
        );
        if (picked == null || picked.files.isEmpty) {
          return null;
        }
        final storageRoot = (await engineDirectory()).path;
        final vitaRoot = (await vitaDirectory()).path;
        final cacheRoot = (await cacheDirectory()).path;
        HinokiInstallResult? lastResult;
        for (final f in picked.files) {
          final sourcePath = f.path;
          if (sourcePath == null) continue;
          final file = File(sourcePath);
          final expectedLength = await file.exists() ? await file.length() : -1;
          final res = await HinokiInternalBridge.installContent(
            path: sourcePath,
            storageRoot: storageRoot,
            vitaRoot: vitaRoot,
            cacheRoot: cacheRoot,
          );
          if (res.ok && expectedLength >= 0) {
            await StoragePickerCopies.discardAfterVerifiedImport(
              sourcePath,
              expectedLength: expectedLength,
            );
          }
          lastResult = res;
          if (!res.ok) {
            return res;
          }
        }
        return lastResult;
      });

  static Future<List<HinokiInstallResult>?> importGames({String zrif = ''}) =>
      StorageImportActivity.run(() async {
        await ensureLayout();
        final picked = await FilePicker.pickFiles(
          allowMultiple: true,
          type: FileType.custom,
          allowedExtensions: const <String>['vpk', 'pkg', 'zip'],
          withData: false,
          lockParentWindow: true,
        );
        if (picked == null) return null;
        final results = <HinokiInstallResult>[];
        final storageRoot = (await engineDirectory()).path;
        final vitaRoot = (await vitaDirectory()).path;
        final cacheRoot = (await cacheDirectory()).path;
        for (final f in picked.files) {
          final sourcePath = f.path;
          if (sourcePath == null) continue;
          final file = File(sourcePath);
          final expectedLength = await file.exists() ? await file.length() : -1;
          final lowerPath = sourcePath.toLowerCase();
          if ((lowerPath.endsWith('.vpk') || lowerPath.endsWith('.zip')) &&
              await VitaVitaminDetector.isVitaminArchive(sourcePath)) {
            _log.w('Blocked Vitamin PS Vita dump on import: $sourcePath');
            if (expectedLength >= 0) {
              await StoragePickerCopies.discardAfterVerifiedImport(
                sourcePath,
                expectedLength: expectedLength,
              );
            }
            results.add(
              const HinokiInstallResult(
                ok: false,
                message: vitaminDumpErrorCode,
              ),
            );
            continue;
          }
          final res = await HinokiInternalBridge.installContent(
            path: sourcePath,
            zrif: zrif,
            storageRoot: storageRoot,
            vitaRoot: vitaRoot,
            cacheRoot: cacheRoot,
          );
          results.add(res);
          if (res.ok && expectedLength >= 0) {
            await StoragePickerCopies.discardAfterVerifiedImport(
              sourcePath,
              expectedLength: expectedLength,
            );
          }
        }
        if (results.any((r) => r.ok)) await syncInstalledTitles();
        return results;
      });

  static Future<HinokiLaunchOutcome> launch({
    required String romPath,
    required String title,
    required Locale uiLocale,
  }) async {
    await ensureLayout();
    final avail = await availability();
    if (!avail.ready) {
      return HinokiLaunchOutcome.failure(avail.state.name, avail.detail);
    }

    final storageRoot = (await engineDirectory()).path;
    final prevJournal = await HinokiInternalBridge.takePreviousLaunchJournal(storageRoot);
    if (prevJournal != null && prevJournal.isNotEmpty) {
      _log.i('Previous Hinoki launch journal:\n$prevJournal');
    }

    String? titleId;
    if (romPath.toLowerCase().endsWith('.psvita')) {
      titleId = await VitaTitleExtractor.extractTitleId(romPath);
    } else if (romPath.toLowerCase().endsWith('.vpk')) {
      if (await VitaVitaminDetector.isVitaminArchive(romPath)) {
        _log.w('Blocked Vitamin PS Vita dump on launch: $romPath');
        return const HinokiLaunchOutcome.failure(vitaminDumpErrorCode);
      }
      final res = await HinokiInternalBridge.installContent(
        path: romPath,
        storageRoot: storageRoot,
        vitaRoot: (await vitaDirectory()).path,
        cacheRoot: (await cacheDirectory()).path,
      );
      if (!res.ok) {
        return HinokiLaunchOutcome.failure('bootFailed', res.message);
      }
      await syncInstalledTitles();
      final apps = await HinokiInternalBridge.installedApps(
        storageRoot: storageRoot,
        vitaRoot: (await vitaDirectory()).path,
        cacheRoot: (await cacheDirectory()).path,
      );
      if (apps.isNotEmpty) titleId = apps.last.titleId;
    }

    if (titleId == null || titleId.isEmpty) {
      return const HinokiLaunchOutcome.failure('missingTitleId');
    }

    EmulatorMemoryCleanup.releaseFrontendCaches(stage: 'hinoki-launch');

    final jit = await HinokiJitService.ensure();
    if (!jit.success) {
      return HinokiLaunchOutcome.failure(jit.error ?? 'jitUnavailable', jit.detail);
    }

    final gameKey = 'title:$titleId';
    final resolved = await settings.resolveForGame(gameKey);
    final overlay = await settings.overlayLevel();

    final localeTag = (uiLocale.languageCode.toLowerCase() == 'zh' &&
            (uiLocale.scriptCode?.toLowerCase() == 'hant' ||
                const <String>{'TW', 'HK', 'MO'}
                    .contains(uiLocale.countryCode?.toUpperCase())))
        ? 'zh_Hant'
        : uiLocale.languageCode.toLowerCase();

    final texts = <String, String>{
      'resume': HinokiLocale.forLocale(uiLocale, 'resume'),
      'quit': HinokiLocale.forLocale(uiLocale, 'quit'),
      'saveStates': HinokiLocale.forLocale(uiLocale, 'saveStates'),
      'saveStateMenu': HinokiLocale.forLocale(uiLocale, 'saveStateMenu'),
      'loadStateMenu': HinokiLocale.forLocale(uiLocale, 'loadStateMenu'),
      'slotLabel': HinokiLocale.forLocale(uiLocale, 'slotLabel'),
      'slotEmpty': HinokiLocale.forLocale(uiLocale, 'slotEmpty'),
      'displaySection': HinokiLocale.forLocale(uiLocale, 'displaySection'),
      'appliesNow': HinokiLocale.forLocale(uiLocale, 'appliesNow'),
      'appliesNextLaunch': HinokiLocale.forLocale(uiLocale, 'appliesNextLaunch'),
      'gameScope': HinokiLocale.forLocale(uiLocale, 'gameScope'),
      'rearTouch': HinokiLocale.forLocale(uiLocale, 'rearTouch'),
      'showTouchControls': HinokiLocale.forLocale(uiLocale, 'showTouchControls'),
      'overlay': HinokiLocale.forLocale(uiLocale, 'overlay'),
      'renderer': HinokiLocale.forLocale(uiLocale, 'renderer'),
      'rendererMetalNative': HinokiLocale.forLocale(uiLocale, 'rendererMetalNative'),
      'rendererVulkanMoltenVk': HinokiLocale.forLocale(uiLocale, 'rendererVulkanMoltenVk'),
      'resolution': HinokiLocale.forLocale(uiLocale, 'resolution'),
      'screenFilter': HinokiLocale.forLocale(uiLocale, 'screenFilter'),
      'anisotropic': HinokiLocale.forLocale(uiLocale, 'anisotropic'),
      'volume': HinokiLocale.forLocale(uiLocale, 'volume'),
      'vsync': HinokiLocale.forLocale(uiLocale, 'vsync'),
      'highAccuracy': HinokiLocale.forLocale(uiLocale, 'highAccuracy'),
      'textureCache': HinokiLocale.forLocale(uiLocale, 'textureCache'),
      'stretch': HinokiLocale.forLocale(uiLocale, 'stretch'),
      'ngs': HinokiLocale.forLocale(uiLocale, 'ngs'),
      'pstv': HinokiLocale.forLocale(uiLocale, 'pstv'),
      'asyncShaders': HinokiLocale.forLocale(uiLocale, 'asyncShaders'),
      'cpuOpt': HinokiLocale.forLocale(uiLocale, 'cpuOpt'),
      'fpsHack': HinokiLocale.forLocale(uiLocale, 'fpsHack'),
      'on': HinokiLocale.forLocale(uiLocale, 'on'),
      'off': HinokiLocale.forLocale(uiLocale, 'off'),
      'simple': HinokiLocale.forLocale(uiLocale, 'simple'),
      'detailed': HinokiLocale.forLocale(uiLocale, 'detailed'),
      'back': HinokiLocale.forLocale(uiLocale, 'back'),
    };

    final sub = HinokiInternalBridge.settingChanges.listen((change) {
      final k = change['key'];
      final v = change['value'];
      if (k != null && v != null) {
        settings.setValue(key: k, value: v, gameKey: gameKey);
      }
    });
    final ovSub = HinokiInternalBridge.overlayChanges.listen((level) {
      settings.setOverlayLevel(level);
    });

    final result = await HinokiInternalBridge.launch(
      titleId: titleId,
      title: title,
      locale: localeTag,
      storageRoot: storageRoot,
      vitaRoot: (await vitaDirectory()).path,
      cacheRoot: (await cacheDirectory()).path,
      settings: resolved,
      overlay: overlay,
      texts: texts,
    );

    if (result['ok'] != true) {
      await sub.cancel();
      await ovSub.cancel();
      return HinokiLaunchOutcome.failure(
        result['error']?.toString() ?? 'bootFailed',
        result['detail']?.toString(),
      );
    }

    unawaited(
      HinokiInternalBridge.sessionEvents
          .firstWhere((e) => e['event'] == 'ended' || e['event'] == 'stopped' || e['event'] == 'error')
          .whenComplete(() async {
            await sub.cancel();
            await ovSub.cancel();
            EmulatorMemoryCleanup.releaseFrontendCaches(
              stage: 'hinoki-session-end',
            );
          }),
    );

    return const HinokiLaunchOutcome.success();
  }
}
