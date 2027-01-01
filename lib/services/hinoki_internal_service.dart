import 'dart:async';
import 'dart:io';
import 'dart:ui' show Locale, PlatformDispatcher;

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
import 'game_file_deletion.dart';
import 'hinoki_jit_service.dart';
import 'hinoki_settings_service.dart';
import 'logger_service.dart';
import 'storage/storage_import_activity.dart';
import 'storage/storage_picker_copies.dart';
import 'vita_local_media_service.dart';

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

  /// Maps a single [locale] to Sony's PS Vita `SceSystemParamLang` integer
  /// (`vita3k/util/include/util/system.h`), or `null` when PS Vita does not
  /// support that language.
  static int? _vitaSystemLangOrNull(Locale locale) {
    final lang = locale.languageCode.toLowerCase();
    final country = locale.countryCode?.toUpperCase();
    final script = locale.scriptCode?.toLowerCase();
    return switch (lang) {
      'ja' => 0, // SCE_SYSTEM_PARAM_LANG_JAPANESE
      'en' => country == 'GB' ? 18 : 1, // ENGLISH_GB / ENGLISH_US
      'fr' => 2, // SCE_SYSTEM_PARAM_LANG_FRENCH
      'es' => 3, // SCE_SYSTEM_PARAM_LANG_SPANISH
      'de' => 4, // SCE_SYSTEM_PARAM_LANG_GERMAN
      'it' => 5, // SCE_SYSTEM_PARAM_LANG_ITALIAN
      'nl' => 6, // SCE_SYSTEM_PARAM_LANG_DUTCH
      'pt' => country == 'BR' ? 17 : 7, // PORTUGUESE_BR / PORTUGUESE_PT
      'ru' => 8, // SCE_SYSTEM_PARAM_LANG_RUSSIAN
      'ko' => 9, // SCE_SYSTEM_PARAM_LANG_KOREAN
      'zh' =>
        (script == 'hant' ||
                (script != 'hans' &&
                    const <String>{'TW', 'HK', 'MO'}.contains(country)))
            ? 10 // SCE_SYSTEM_PARAM_LANG_CHINESE_T
            : 11, // SCE_SYSTEM_PARAM_LANG_CHINESE_S
      'fi' => 12, // SCE_SYSTEM_PARAM_LANG_FINNISH
      'sv' => 13, // SCE_SYSTEM_PARAM_LANG_SWEDISH
      'da' => 14, // SCE_SYSTEM_PARAM_LANG_DANISH
      'nb' || 'nn' || 'no' => 15, // SCE_SYSTEM_PARAM_LANG_NORWEGIAN
      'pl' => 16, // SCE_SYSTEM_PARAM_LANG_POLISH
      'tr' => 19, // SCE_SYSTEM_PARAM_LANG_TURKISH
      _ => null,
    };
  }

  /// Maps a single [locale] to Sony's PS Vita `SceSystemParamLang` integer,
  /// defaulting to English US (`1`) when unsupported.
  static int vitaSystemLangForLocale(Locale locale) =>
      _vitaSystemLangOrNull(locale) ?? 1;

  /// Resolves PS Vita's system language from the iPhone's preferred locale
  /// list (`PlatformDispatcher.instance.locales` / `NSLocale.preferredLanguages`)
  /// in priority order, falling back to [fallbackLocale] and finally English US
  /// (`1`) when no preferred language is supported by PS Vita.
  static int vitaSystemLangForDeviceLocales(
    Iterable<Locale> deviceLocales, {
    Locale? fallbackLocale,
  }) {
    for (final locale in deviceLocales) {
      final mapped = _vitaSystemLangOrNull(locale);
      if (mapped != null) return mapped;
    }
    if (fallbackLocale != null) {
      final mapped = _vitaSystemLangOrNull(fallbackLocale);
      if (mapped != null) return mapped;
    }
    return 1; // SCE_SYSTEM_PARAM_LANG_ENGLISH_US
  }

  static final RegExp _safeTitleIdPattern = RegExp(
    r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$',
  );
  static final RegExp _bracketTitleIdPattern = RegExp(
    r'\[([A-Za-z0-9]{9})\]',
  );

  static bool _isSafeTitleId(String value) {
    if (value.isEmpty ||
        value == '.' ||
        value == '..' ||
        value.contains('..') ||
        value.contains('/') ||
        value.contains('\\')) {
      return false;
    }
    return _safeTitleIdPattern.hasMatch(value);
  }

  static Future<String?> _extractTitleIdForDelete(String romPath) async {
    if (!romPath.toLowerCase().endsWith('.psvita')) return null;
    final fromFile = (await VitaTitleExtractor.extractTitleId(romPath))?.trim();
    if (fromFile != null && _isSafeTitleId(fromFile)) {
      return fromFile;
    }
    final match = _bracketTitleIdPattern.firstMatch(
      path.basenameWithoutExtension(romPath),
    );
    final fromName = match?.group(1)?.trim();
    if (fromName != null && _isSafeTitleId(fromName)) {
      return fromName;
    }
    return null;
  }

  static Future<bool> _deleteChildIfExists(
    Directory parent,
    List<String> segments,
  ) async {
    final parentNorm = path.normalize(parent.path);
    final target = path.normalize(path.joinAll(<String>[parentNorm, ...segments]));
    if (!path.isWithin(parentNorm, target)) {
      throw FileSystemException(
        'Refusing to delete path outside Hinoki root',
        target,
      );
    }
    final type = await FileSystemEntity.type(target, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return false;
    }
    if (type == FileSystemEntityType.link) {
      await Link(target).delete();
      return true;
    }
    if (type == FileSystemEntityType.directory) {
      await Directory(target).delete(recursive: true);
      return true;
    }
    if (type == FileSystemEntityType.file) {
      await File(target).delete();
      return true;
    }
    return false;
  }

  /// Deletes a PS Vita game from RewindBox's library and Hinoki's installed
  /// Vita filesystem (`ux0/app/<titleId>`, `license`, `patch`, `addcont`, and
  /// per-title shader caches/config), while keeping user saves
  /// (`ux0/user/*/savedata/<titleId>`) and savestates intact.
  static Future<void> deleteGame(String romPath) async {
    await ensureLayout();
    final titleId = await _extractTitleIdForDelete(romPath);
    await GameFileDeletion.delete(romPath);
    if (titleId == null) {
      _log.i('Hinoki deleteGame: removed non-stub file ${path.basename(romPath)}');
      return;
    }

    final vitaDir = await vitaDirectory();
    final cacheDir = await cacheDirectory();
    final engineDir = await engineDirectory();
    final gamesDir = await gamesDirectory();
    var removedCount = 0;

    // Authoritative removal of the installed app tree so future syncs never
    // resurrect the deleted game.
    if (await _deleteChildIfExists(vitaDir, <String>['ux0', 'app', titleId])) {
      removedCount++;
    }

    // Best-effort cleanup of auxiliary installed content and per-title caches.
    // Savedata (ux0/user/*/savedata) and Engine/savestates are intentionally kept.
    final auxiliary = <(Directory, List<String>)>[
      (vitaDir, <String>['ux0', 'license', titleId]),
      (vitaDir, <String>['ux0', 'patch', titleId]),
      (vitaDir, <String>['ux0', 'addcont', titleId]),
      (cacheDir, <String>['shaders', titleId]),
      (cacheDir, <String>['shaderlog', titleId]),
      (engineDir, <String>['config', 'config_$titleId.xml']),
    ];
    for (final (root, segments) in auxiliary) {
      try {
        if (await _deleteChildIfExists(root, segments)) removedCount++;
      } catch (error) {
        _log.w(
          'Hinoki deleteGame: could not remove ${segments.join('/')} for $titleId: $error',
        );
      }
    }

    // Remove any duplicate `.psvita` stubs in `Hinoki/Games` pointing to the
    // same Title ID so no stale stub lingers.
    if (await gamesDir.exists()) {
      await for (final entity in gamesDir.list(followLinks: false)) {
        if (entity is! File || !entity.path.toLowerCase().endsWith('.psvita')) {
          continue;
        }
        try {
          final stubTitle = (await entity.readAsString()).trim();
          if (stubTitle == titleId) {
            await entity.delete();
            removedCount++;
          }
        } catch (error) {
          _log.w('Hinoki deleteGame: failed inspecting stub ${entity.path}: $error');
        }
      }
    }

    _log.i(
      'Hinoki deleteGame: removed $titleId ($removedCount installed path(s) deleted; saves preserved)',
    );
  }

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
    final vitaDir = await vitaDirectory();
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
      final stubName = '$effectiveName [${app.titleId}].psvita';
      final stub = File(path.join(gamesDir.path, stubName));
      if (!await stub.exists() || (await stub.readAsString()).trim() != app.titleId) {
        await stub.writeAsString('${app.titleId}\n');
        written++;
      }
      // Best-effort instant wallpaper from the player's own installed sce_sys
      // (pic0.png / livearea/contents/bg.png), never overwriting existing art.
      await VitaLocalMediaService.ensureLocalFanart(
        titleId: app.titleId,
        romName: stubName,
        vitaRootOverride: vitaDir,
      );
    }
    var pruned = 0;
    if (await gamesDir.exists()) {
      await for (final entity in gamesDir.list(followLinks: false)) {
        if (entity is! File || !entity.path.toLowerCase().endsWith('.psvita')) {
          continue;
        }
        try {
          final stubTitle = (await entity.readAsString()).trim();
          if (!_isSafeTitleId(stubTitle)) continue;
          final installedDir = Directory(
            path.join(vitaDir.path, 'ux0', 'app', stubTitle),
          );
          if (!await installedDir.exists()) {
            await entity.delete();
            pruned++;
          }
        } catch (error) {
          _log.w('Hinoki syncInstalledTitles: stub check failed for ${entity.path}: $error');
        }
      }
    }
    _log.i(
      'Hinoki syncInstalledTitles: ${apps.length} app(s), $written stub(s) updated, $pruned stale stub(s) pruned in ${gamesDir.path}',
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
    final rawDeviceLocales = PlatformDispatcher.instance.locales;
    final effectiveDeviceLocales = rawDeviceLocales.isNotEmpty
        ? rawDeviceLocales
        : <Locale>[PlatformDispatcher.instance.locale];
    final sysLang = vitaSystemLangForDeviceLocales(
      effectiveDeviceLocales,
      fallbackLocale: uiLocale,
    );
    resolved['sys-lang'] = sysLang.toString();
    _log.i(
      'Hinoki launch: titleId=$titleId sysLang=$sysLang '
      'deviceLocales=${effectiveDeviceLocales.map((l) => l.toLanguageTag()).join(",")}',
    );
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
