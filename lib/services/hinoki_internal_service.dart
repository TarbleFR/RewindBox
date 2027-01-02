import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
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

class HinokiPkgLicenseRequest {
  const HinokiPkgLicenseRequest({
    required this.fileName,
    required this.titleId,
    required this.contentId,
    required this.kind,
  });

  final String fileName;
  final String titleId;
  final String contentId;
  final String kind;

  String get displayId => contentId.isNotEmpty ? contentId : titleId;
}

class HinokiPkgLicenseResolution {
  const HinokiPkgLicenseResolution.zrif(this.zrif) : importedFromFiles = false;
  const HinokiPkgLicenseResolution.importedFiles()
    : zrif = '',
      importedFromFiles = true;

  final String zrif;
  final bool importedFromFiles;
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
  static const String licenseRequiredPrefix = 'LICENSE_REQUIRED:';
  static const String licensesInstalledPrefix = 'LICENSES_INSTALLED:';

  static const Set<String> _licenseExtensions = <String>{
    '.zrif',
    '.rif',
    '.bin',
    '.txt',
    '.tsv',
  };

  static const Set<String> _licensePickerExtensions = <String>{
    ..._licenseExtensions,
    '.zip',
  };

  static const Set<String> _gamePickerExtensions = <String>{
    '.vpk',
    '.pkg',
    '.zip',
    ..._licenseExtensions,
  };

  static int? parseLicensesInstalledCount(String message) {
    if (!message.startsWith(licensesInstalledPrefix)) return null;
    return int.tryParse(message.substring(licensesInstalledPrefix.length).trim());
  }

  static HinokiPkgLicenseRequest? parseLicenseRequired(
    String message,
    String fileName,
  ) {
    if (!message.startsWith(licenseRequiredPrefix)) return null;
    final parts = message.substring(licenseRequiredPrefix.length).split('|');
    return HinokiPkgLicenseRequest(
      fileName: fileName,
      titleId: parts.isNotEmpty ? parts[0].trim() : '',
      contentId: parts.length > 1 ? parts[1].trim() : '',
      kind: parts.length > 2 ? parts[2].trim() : '',
    );
  }

  /// Reads the tiny header and optional `param.sfo` of a `.pkg` without
  /// loading the payload into memory, returning an install priority:
  /// `2` = base game, `3` = update/patch (`gp`), `4` = DLC, `5` = theme/other.
  static Future<int> _pkgOrderRank(String pkgPath) async {
    RandomAccessFile? raf;
    try {
      final file = File(pkgPath);
      final length = await file.length();
      if (length < 0x80) return 5;
      raf = await file.open();
      final header = await raf.read(0x80);
      if (header.length < 0x80) return 5;
      final hdr = ByteData.sublistView(header);
      if (hdr.getUint32(0, Endian.big) != 0x7F504B47) return 5;
      var infoOffset = hdr.getUint32(8, Endian.big);
      final infoCount = hdr.getUint32(12, Endian.big).clamp(0, 64);
      var contentType = 0;
      var sfoOffset = 0;
      var sfoSize = 0;
      for (var i = 0; i < infoCount; i++) {
        if (infoOffset + 16 > length) break;
        await raf.setPosition(infoOffset);
        final block = await raf.read(16);
        if (block.length < 16) break;
        final bd = ByteData.sublistView(block);
        final type = bd.getUint32(0, Endian.big);
        final size = bd.getUint32(4, Endian.big);
        if (type == 2) {
          contentType = bd.getUint32(8, Endian.big);
        } else if (type == 14) {
          sfoOffset = bd.getUint32(8, Endian.big);
          sfoSize = bd.getUint32(12, Endian.big);
        }
        infoOffset += 8 + size;
      }
      if (contentType == 0x16) return 4; // DLC
      if (contentType == 0x1F) return 5; // Theme
      if (contentType != 0x15) return 5;
      if (sfoSize > 20 && sfoSize < 256 * 1024 && sfoOffset + sfoSize <= length) {
        await raf.setPosition(sfoOffset);
        final sfo = await raf.read(sfoSize);
        if (_sfoCategoryIsPatch(sfo)) return 3; // Update
      }
      return 2; // Base game
    } catch (_) {
      return 5;
    } finally {
      await raf?.close();
    }
  }

  static bool _sfoCategoryIsPatch(Uint8List sfo) {
    if (sfo.length < 20) return false;
    final bd = ByteData.sublistView(sfo);
    if (bd.getUint32(0, Endian.big) != 0x00505346) return false;
    final keyTableOffset = bd.getUint32(8, Endian.little);
    final dataTableOffset = bd.getUint32(12, Endian.little);
    final entryCount = bd.getUint32(16, Endian.little).clamp(0, 256);
    for (var i = 0; i < entryCount; i++) {
      final entryOff = 20 + i * 16;
      if (entryOff + 16 > sfo.length) break;
      final keyOff = keyTableOffset + bd.getUint16(entryOff, Endian.little);
      final dataLen = bd.getUint32(entryOff + 4, Endian.little);
      final dataOff = dataTableOffset + bd.getUint32(entryOff + 12, Endian.little);
      if (keyOff >= sfo.length || dataOff >= sfo.length) continue;
      var keyEnd = keyOff;
      while (keyEnd < sfo.length && sfo[keyEnd] != 0) {
        keyEnd++;
      }
      final key = String.fromCharCodes(sfo.sublist(keyOff, keyEnd));
      if (key == 'CATEGORY') {
        final end = (dataOff + dataLen).clamp(dataOff, sfo.length);
        final val = String.fromCharCodes(sfo.sublist(dataOff, end))
            .replaceAll('\x00', '')
            .trim()
            .toLowerCase();
        return val.startsWith('gp');
      }
    }
    return false;
  }

  static Future<int> _importRankForPath(String filePath) async {
    final ext = path.extension(filePath).toLowerCase();
    if (_licenseExtensions.contains(ext)) return 0;
    if (ext == '.zip') return 1;
    if (ext == '.pkg') return _pkgOrderRank(filePath);
    return 5;
  }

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

  /// Registers one or more pasted zRIF license keys (or a pasted TSV snippet).
  static Future<HinokiInstallResult> installZrif(String zrif) async {
    await ensureLayout();
    return HinokiInternalBridge.installZrif(
      zrif: zrif,
      storageRoot: (await engineDirectory()).path,
      vitaRoot: (await vitaDirectory()).path,
      cacheRoot: (await cacheDirectory()).path,
    );
  }

  /// Imports PS Vita license keys from individual files (`.zrif`, `.tsv`,
  /// `work.bin`, `.rif`, `.txt`) or from a `.zip` folder archive.
  static Future<List<HinokiInstallResult>?> importLicenses() =>
      StorageImportActivity.run(() async {
        await ensureLayout();
        final picked = await FilePicker.pickFiles(
          allowMultiple: true,
          type: FileType.any,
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
          final ext = path.extension(sourcePath).toLowerCase();
          try {
            if (!_licensePickerExtensions.contains(ext)) {
              results.add(
                HinokiInstallResult(
                  ok: false,
                  message: 'UNSUPPORTED_FILE:${path.basename(sourcePath)}',
                ),
              );
              continue;
            }
            if (ext == '.zip' &&
                await VitaVitaminDetector.isVitaminArchive(sourcePath)) {
              _log.w('Blocked Vitamin PS Vita dump on license import: $sourcePath');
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
              storageRoot: storageRoot,
              vitaRoot: vitaRoot,
              cacheRoot: cacheRoot,
            );
            results.add(res);
          } finally {
            if (expectedLength >= 0) {
              await StoragePickerCopies.discardAfterVerifiedImport(
                sourcePath,
                expectedLength: expectedLength,
              );
            }
          }
        }
        return results;
      });

  static Future<List<HinokiInstallResult>?> importGames({
    String zrif = '',
    Future<HinokiPkgLicenseResolution?> Function(HinokiPkgLicenseRequest request)?
        onPkgLicenseNeeded,
  }) =>
      StorageImportActivity.run(() async {
        await ensureLayout();
        final picked = await FilePicker.pickFiles(
          allowMultiple: true,
          type: FileType.any,
          withData: false,
          lockParentWindow: true,
        );
        if (picked == null) return null;

        final entries = <({String path, int rank, int index})>[];
        for (var i = 0; i < picked.files.length; i++) {
          final p = picked.files[i].path;
          if (p == null) continue;
          entries.add((path: p, rank: await _importRankForPath(p), index: i));
        }
        entries.sort((a, b) {
          final cmp = a.rank.compareTo(b.rank);
          return cmp != 0 ? cmp : a.index.compareTo(b.index);
        });

        final results = <HinokiInstallResult>[];
        var anyAppContentOk = false;
        final storageRoot = (await engineDirectory()).path;
        final vitaRoot = (await vitaDirectory()).path;
        final cacheRoot = (await cacheDirectory()).path;

        for (final entry in entries) {
          final sourcePath = entry.path;
          final file = File(sourcePath);
          final expectedLength = await file.exists() ? await file.length() : -1;
          final ext = path.extension(sourcePath).toLowerCase();
          try {
            if (!_gamePickerExtensions.contains(ext)) {
              results.add(
                HinokiInstallResult(
                  ok: false,
                  message: 'UNSUPPORTED_FILE:${path.basename(sourcePath)}',
                ),
              );
              continue;
            }
            if ((ext == '.vpk' || ext == '.zip') &&
                await VitaVitaminDetector.isVitaminArchive(sourcePath)) {
              _log.w('Blocked Vitamin PS Vita dump on import: $sourcePath');
              results.add(
                const HinokiInstallResult(
                  ok: false,
                  message: vitaminDumpErrorCode,
                ),
              );
              continue;
            }
            var res = await HinokiInternalBridge.installContent(
              path: sourcePath,
              zrif: zrif,
              storageRoot: storageRoot,
              vitaRoot: vitaRoot,
              cacheRoot: cacheRoot,
            );

            if (!res.ok && onPkgLicenseNeeded != null) {
              var attempts = 0;
              while (!res.ok && attempts < 2) {
                final req = parseLicenseRequired(
                  res.message,
                  path.basename(sourcePath),
                );
                if (req == null) break;
                final resolution = await onPkgLicenseNeeded(req);
                if (resolution == null) break;
                attempts++;
                res = await HinokiInternalBridge.installContent(
                  path: sourcePath,
                  zrif: resolution.zrif,
                  storageRoot: storageRoot,
                  vitaRoot: vitaRoot,
                  cacheRoot: cacheRoot,
                );
              }
            }

            results.add(res);
            if (res.ok && parseLicensesInstalledCount(res.message) == null) {
              anyAppContentOk = true;
            }
          } finally {
            if (expectedLength >= 0) {
              await StoragePickerCopies.discardAfterVerifiedImport(
                sourcePath,
                expectedLength: expectedLength,
              );
            }
          }
        }
        if (anyAppContentOk) await syncInstalledTitles();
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

    final gameKey = 'title:$titleId';
    final resolved = await settings.resolveForGame(gameKey);
    final cpuBackend = (resolved['cpu-backend'] ?? 'auto').toLowerCase();
    if (cpuBackend == 'interpreter') {
      _log.i('Hinoki launch: CPU backend=interpreter (skipping LocalDevVPN/JIT)');
    } else if (cpuBackend == 'jit') {
      final jit = await HinokiJitService.ensure(
        allowInteractivePairingPrompt: true,
      );
      if (!jit.success) {
        return HinokiLaunchOutcome.failure(
          jit.error ?? 'jitUnavailable',
          jit.detail,
        );
      }
    } else {
      final jit = await HinokiJitService.ensure(
        allowInteractivePairingPrompt: false,
      );
      if (!jit.success) {
        _log.w(
          'Hinoki JIT unavailable (${jit.error}: ${jit.detail}); '
          'falling back to CPU interpreter without LocalDevVPN',
        );
      }
    }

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
      'cpuBackend': HinokiLocale.forLocale(uiLocale, 'cpuBackend'),
      'cpuBackendAuto': HinokiLocale.forLocale(uiLocale, 'cpuBackendAuto'),
      'cpuBackendJit': HinokiLocale.forLocale(uiLocale, 'cpuBackendJit'),
      'cpuBackendInterpreter': HinokiLocale.forLocale(uiLocale, 'cpuBackendInterpreter'),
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
