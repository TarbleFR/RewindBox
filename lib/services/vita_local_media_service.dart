import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;

import '../providers/file_provider.dart';
import '../utils/vita_title_extractor.dart';
import 'hinoki_internal_service.dart';
import 'logger_service.dart';
import 'screenscraper/media_downloader.dart';
import 'screenscraper/media_resolver.dart';

/// Extracts official on-device artwork (`sce_sys/pic0.png` and
/// `sce_sys/livearea/contents/bg.png`) from the player's own installed PS Vita
/// titles under `Documents/Hinoki/Vita/ux0/app/<TITLEID>/`.
///
/// Zero network, zero external dependencies, 100 % legal (reads only files the
/// player already installed on their device). Used as an immediate wallpaper
/// (`fanart`) fallback so PS Vita playlists are never blank even when online
/// catalogues lack a fanart for a title.
abstract final class VitaLocalMediaService {
  static final _log = LoggerService.instance;

  /// Standard PS Vita Title ID (9 alphanumeric characters, e.g. `PCSE00001`).
  static final RegExp titleIdPattern = RegExp(r'^[A-Za-z0-9]{9}$');

  /// Title ID written in brackets inside `.psvita` stub names
  /// (`Dungeon Hunter Alliance [PCSE00001].psvita`).
  static final RegExp bracketTitleIdPattern = RegExp(r'\[([A-Za-z0-9]{9})\]');

  /// Maximum file size read from `sce_sys` (8 MiB).
  static const int maxLocalImageBytes = 8 * 1024 * 1024;

  static const Set<String> _vitaExtensions = {'psvita', 'vpk'};
  static const List<String> _imageExtensions = ['png', 'jpg', 'jpeg', 'webp'];

  /// Relative paths inside `ux0/app/<TITLEID>/` ordered by visual quality:
  /// `pic0.png` (960x544 full-screen launch artwork) first, then LiveArea
  /// widescreen backgrounds (`bg.png` / `bg0.png`, 840x500).
  static const List<List<String>> _wallpaperCandidates = [
    ['sce_sys', 'pic0.png'],
    ['sce_sys', 'livearea', 'contents', 'bg.png'],
    ['sce_sys', 'livearea', 'contents', 'bg0.png'],
    ['sce_sys', 'pic0.jpg'],
    ['sce_sys', 'livearea', 'contents', 'bg.jpg'],
  ];

  /// Overrides `HinokiInternalService.vitaDirectory()` in unit tests.
  @visibleForTesting
  static Future<Directory> Function()? vitaDirectoryOverride;

  /// Resolves a validated PS Vita Title ID from metadata, `.psvita` stub
  /// contents, or `[TITLEID]` tags in the filename / path.
  static Future<String?> resolveTitleId({
    String? existingTitleId,
    String? filename,
    String? romPath,
  }) async {
    final direct = existingTitleId?.trim() ?? '';
    if (titleIdPattern.hasMatch(direct)) return direct.toUpperCase();

    if (romPath != null && romPath.toLowerCase().endsWith('.psvita')) {
      final fromStub = (await VitaTitleExtractor.extractTitleId(romPath))
          ?.trim();
      if (fromStub != null && titleIdPattern.hasMatch(fromStub)) {
        return fromStub.toUpperCase();
      }
    }

    for (final candidate in <String?>[
      filename,
      if (romPath != null && romPath.isNotEmpty) path.basename(romPath),
    ]) {
      if (candidate == null || candidate.isEmpty) continue;
      final match = bracketTitleIdPattern.firstMatch(candidate);
      final id = match?.group(1)?.trim() ?? '';
      if (titleIdPattern.hasMatch(id)) return id.toUpperCase();
    }

    return null;
  }

  static Future<Directory> _resolveVitaRoot(Directory? override) async {
    if (override != null) return override;
    final hook = vitaDirectoryOverride;
    if (hook != null) return hook();
    return HinokiInternalService.vitaDirectory();
  }

  static Future<File?> _findCaseInsensitivePath(
    Directory root,
    List<String> segments,
  ) async {
    final rootNorm = path.normalize(root.path);
    var currentDir = Directory(rootNorm);
    if (!await currentDir.exists()) return null;

    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      final isLast = i == segments.length - 1;
      final directPath = path.normalize(path.join(currentDir.path, seg));
      if (!path.isWithin(rootNorm, directPath)) return null;

      if (isLast) {
        final directFile = File(directPath);
        if (await directFile.exists()) return directFile;
      } else {
        final directSub = Directory(directPath);
        if (await directSub.exists()) {
          currentDir = directSub;
          continue;
        }
      }

      // Case-insensitive fallback for case-sensitive filesystems (iOS APFS / Linux).
      final lowerSeg = seg.toLowerCase();
      FileSystemEntity? matched;
      try {
        await for (final entity in currentDir.list(followLinks: false)) {
          if (path.basename(entity.path).toLowerCase() != lowerSeg) continue;
          if (isLast && entity is File) {
            matched = entity;
            break;
          }
          if (!isLast && entity is Directory) {
            matched = entity;
            break;
          }
        }
      } catch (_) {
        return null;
      }

      if (matched == null) return null;
      final matchedNorm = path.normalize(matched.path);
      if (!path.isWithin(rootNorm, matchedNorm)) return null;
      if (isLast) return matched as File;
      currentDir = matched as Directory;
    }

    return null;
  }

  /// Finds all valid local `sce_sys` wallpaper files for [titleId].
  static Future<List<File>> _findLocalWallpapers(
    String titleId, {
    Directory? vitaRootOverride,
  }) async {
    final normalizedId = titleId.trim().toUpperCase();
    if (!titleIdPattern.hasMatch(normalizedId)) return const [];

    final vitaRoot = await _resolveVitaRoot(vitaRootOverride);
    final appRoot = Directory(path.join(vitaRoot.path, 'ux0', 'app'));
    if (!await appRoot.exists()) return const [];

    // Locate the installed title directory safely (handling exact or case-folded IDs).
    Directory? titleDir;
    final direct = Directory(path.join(appRoot.path, normalizedId));
    if (await direct.exists()) {
      titleDir = direct;
    } else {
      try {
        await for (final entity in appRoot.list(followLinks: false)) {
          if (entity is Directory &&
              path.basename(entity.path).toUpperCase() == normalizedId) {
            titleDir = entity;
            break;
          }
        }
      } catch (_) {
        return const [];
      }
    }
    if (titleDir == null) return const [];
    final appRootNorm = path.normalize(appRoot.path);
    if (!path.isWithin(appRootNorm, path.normalize(titleDir.path))) {
      return const [];
    }

    final found = <File>[];
    for (final segments in _wallpaperCandidates) {
      final candidate = await _findCaseInsensitivePath(titleDir, segments);
      if (candidate == null) continue;
      try {
        final len = await candidate.length();
        if (len <= 0 || len > maxLocalImageBytes) continue;
        if (await ScreenscraperMediaDownloader.isValidMediaFile(
          candidate,
          'fanart',
        )) {
          found.add(candidate);
        }
      } catch (_) {
        continue;
      }
    }
    return found;
  }

  /// Returns the highest-priority valid on-device wallpaper (`pic0.png`,
  /// `livearea/contents/bg.png`, …) for [titleId], or null when unavailable.
  static Future<File?> findLocalWallpaperSource(
    String titleId, {
    Directory? vitaRootOverride,
  }) async {
    final all = await _findLocalWallpapers(
      titleId,
      vitaRootOverride: vitaRootOverride,
    );
    return all.isEmpty ? null : all.first;
  }

  /// Whether [existingPath] is byte-identical to a local `sce_sys` wallpaper of
  /// [titleId]. Used during scraping so an online HD fanart can seamlessly
  /// upgrade the local `pic0.png` / `bg.png` without overwriting custom or
  /// previously scraped online fanarts.
  static Future<bool> isCopiedFromLocalSceSys(
    String existingPath,
    String? titleId, {
    Directory? vitaRootOverride,
  }) async {
    if (titleId == null || !titleIdPattern.hasMatch(titleId.trim())) {
      return false;
    }
    final existingFile = File(existingPath);
    if (!await existingFile.exists()) return false;
    final existingLen = await existingFile.length();
    if (existingLen <= 0 || existingLen > maxLocalImageBytes) return false;

    final locals = await _findLocalWallpapers(
      titleId,
      vitaRootOverride: vitaRootOverride,
    );
    if (locals.isEmpty) return false;

    String? existingHash;
    for (final local in locals) {
      try {
        if (await local.length() != existingLen) continue;
        existingHash ??= (await md5.bind(existingFile.openRead()).first)
            .toString();
        final localHash = (await md5.bind(local.openRead()).first).toString();
        if (localHash == existingHash) return true;
      } catch (_) {
        continue;
      }
    }
    return false;
  }

  /// Finds the currently stored valid `fanart` file on disk for a PS Vita ROM,
  /// or null when none exists.
  static Future<File?> findExistingFanart(
    String romName, {
    String? mediaRootOverride,
  }) async {
    final mediaRoot =
        mediaRootOverride ?? await ScreenscraperMediaResolver.getMediaDirectory();
    final base = FileProvider.stripRomExtension(romName, _vitaExtensions);
    for (final ext in _imageExtensions) {
      final candidate = File(
        path.join(mediaRoot, 'vita', 'fanarts', '$base.$ext'),
      );
      if (await ScreenscraperMediaDownloader.isValidMediaFile(
        candidate,
        'fanart',
      )) {
        return candidate;
      }
    }
    return null;
  }

  /// Copies the installed game's official `pic0.png` / `livearea/contents/bg.png`
  /// into `media/vita/fanarts/<base>.<ext>` when no valid fanart exists yet
  /// (or when [forceOverwrite] is true).
  ///
  /// Returns true when a file was written.
  static Future<bool> ensureLocalFanart({
    required String titleId,
    required String romName,
    String? mediaRootOverride,
    Directory? vitaRootOverride,
    bool forceOverwrite = false,
  }) async {
    try {
      if (!forceOverwrite) {
        final existing = await findExistingFanart(
          romName,
          mediaRootOverride: mediaRootOverride,
        );
        if (existing != null) return false;
      }

      final source = await findLocalWallpaperSource(
        titleId,
        vitaRootOverride: vitaRootOverride,
      );
      if (source == null) return false;

      final bytes = await source.readAsBytes();
      if (bytes.length > maxLocalImageBytes ||
          !ScreenscraperMediaDownloader.isValidMediaPayload(
            bytes,
            mediaType: 'fanart',
          )) {
        return false;
      }

      final mediaRoot =
          mediaRootOverride ??
          await ScreenscraperMediaResolver.getMediaDirectory();
      final base = FileProvider.stripRomExtension(romName, _vitaExtensions);
      final rawExt = path.extension(source.path).replaceFirst('.', '').toLowerCase();
      final ext = _imageExtensions.contains(rawExt) ? rawExt : 'png';
      final target = File(
        path.join(mediaRoot, 'vita', 'fanarts', '$base.$ext'),
      );
      await target.parent.create(recursive: true);

      final temp = File('${target.path}.part');
      try {
        if (await temp.exists()) await temp.delete();
        await temp.writeAsBytes(bytes, flush: true);
        if (await target.exists()) await target.delete();
        await temp.rename(target.path);
      } finally {
        if (await temp.exists()) {
          try {
            await temp.delete();
          } catch (_) {}
        }
      }

      for (final other in _imageExtensions) {
        if (other == ext) continue;
        final sibling = File(
          path.join(mediaRoot, 'vita', 'fanarts', '$base.$other'),
        );
        try {
          if (await sibling.exists()) await sibling.delete();
        } catch (_) {}
      }

      _log.i(
        'VitaLocalMedia: extracted ${path.basename(source.path)} for '
        '$titleId -> ${path.basename(target.path)}',
      );
      return true;
    } catch (e) {
      _log.w('VitaLocalMedia: could not extract local fanart for $titleId: $e');
      return false;
    }
  }
}
