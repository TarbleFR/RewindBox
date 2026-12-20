import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../data/datasources/sqlite_service.dart';
import '../models/database_game_model.dart';
import '../providers/file_provider.dart';
import '../repositories/game_repository.dart';
import 'logger_service.dart';
import 'rpcs3_library_file_deletion.dart';
import 'rpcs3_library_service.dart';

/// Why a set of games in the same system was grouped as duplicates.
enum DuplicateMatchReason {
  /// Two entries share the exact same ROM hash (`ssHash` or `raHash`).
  sameHash,

  /// Two entries share the exact same platform Title ID.
  sameTitleId,

  /// Two entries share the same base file name (different folders or formats).
  sameFile,

  /// Two entries resolve to the same normalized game title in the same system.
  sameTitle,
}

/// One copy inside a [DuplicateGameGroup].
@immutable
class DuplicateGameCandidate {
  const DuplicateGameCandidate({
    required this.id,
    required this.systemFolderName,
    required this.systemLabel,
    required this.game,
    required this.displayTitle,
    required this.formatLabel,
    required this.regionLabel,
    required this.sizeBytes,
    required this.keepScore,
  });

  /// Stable unique key for selection state (`system::romPath::filename`).
  final String id;

  final String systemFolderName;
  final String systemLabel;
  final DatabaseGameModel game;
  final String displayTitle;

  /// Upper-case file extension without dot (e.g. `GBA`, `CHD`, `ZIP`), or `PS3`
  /// for virtual RPCS3 installations.
  final String formatLabel;

  /// Extracted region tag if present in the filename (e.g. `Europe`, `USA`),
  /// otherwise empty.
  final String regionLabel;

  /// Physical file size in bytes when measurable locally, or `0` when unknown
  /// or virtual.
  final int sizeBytes;

  /// Heuristic preference score: higher means better candidate to keep.
  final int keepScore;
}

/// One group of duplicate copies belonging to the same system and game.
@immutable
class DuplicateGameGroup {
  const DuplicateGameGroup({
    required this.id,
    required this.systemFolderName,
    required this.systemLabel,
    required this.title,
    required this.reason,
    required this.candidates,
    required this.recommendedKeepId,
  });

  final String id;
  final String systemFolderName;
  final String systemLabel;
  final String title;
  final DuplicateMatchReason reason;

  /// Copies sorted best-to-keep first. Always has at least 2 entries.
  final List<DuplicateGameCandidate> candidates;

  /// Candidate ID recommended to be kept by default.
  final String recommendedKeepId;
}

/// Result of a batch duplicate deletion.
@immutable
class DuplicateDeletionResult {
  const DuplicateDeletionResult({
    required this.deletedCount,
    required this.freedBytes,
    required this.affectedSystems,
    required this.failures,
  });

  final int deletedCount;
  final int freedBytes;
  final Set<String> affectedSystems;
  final List<String> failures;
}

/// Detects duplicate game entries within each system of RewindBox's library and
/// safely removes user-selected duplicate copies while protecting saves,
/// multi-disc sets, companion titles, and shared scraped media.
abstract final class DuplicateGameCleaner {
  static final _log = LoggerService.instance;

  /// Matches disc indicators so Disc 1 and Disc 2 are never merged as
  /// duplicates (aligned with [MultiDiscPlaylists]).
  static final RegExp _discToken = RegExp(
    r'[\(\[]\s*(?:disc|disk|cd|disque|disco)\s*0*([0-9]{1,2})(?:\s*(?:of|/|sur|de)\s*[0-9]{1,2})?\s*[\)\]]',
    caseSensitive: false,
  );

  /// Matches FDS / floppy / tape side tags (`(Side A)`, `(Side B)`).
  static final RegExp _sideToken = RegExp(
    r'[\(\[]\s*side\s*([a-d1-4])\s*[\)\]]',
    caseSensitive: false,
  );

  /// Matches update / DLC / add-on packages that must never be merged with a
  /// base game.
  static final RegExp _addonToken = RegExp(
    r'[\(\[]\s*(?:update|upd|dlc|add-?on|patch|expansion|pack)\b[^\)\]]*[\)\]]|\bv[1-9][0-9]{4,}\b',
    caseSensitive: false,
  );

  /// Matches special build variants kept distinct from retail releases.
  static final RegExp _variantToken = RegExp(
    r'[\(\[]\s*(demo|beta|proto|prototype|sample|kiosk|trial|taikenban|preview|hack|homebrew)\b[^\)\]]*[\)\]]',
    caseSensitive: false,
  );

  /// Matches trailing revision numbers (`(Rev 1)`, `(Rev A)`, `(v1.2)`).
  static final RegExp _revisionToken = RegExp(
    r'[\(\[]\s*(?:rev\s*([0-9]+|[a-z])|v([0-9]+(?:\.[0-9]+)*))\s*[\)\]]',
    caseSensitive: false,
  );

  static final RegExp _bracketedGroups = RegExp(r'[\(\[][^\)\]]*[\)\]]');
  static final RegExp _nonAlnum = RegExp(r'[^a-z0-9]+');
  static final RegExp _trailingNumber = RegExp(r'(?:^|\s)([0-9]{1,3}|ii|iii|iv|vi|vii|viii|ix|x)$');

  static const Set<String> _ignoredGenericTitles = {
    'unknown',
    'untitled',
    'bios',
    'firmware',
    'system',
    'menu',
    'boot',
    'game',
  };

  /// Descriptor sheets whose companion track files in the same folder must
  /// never be treated as deletable duplicates of the descriptor.
  static const Set<String> _sheetExtensions = {'.cue', '.gdi', '.ccd', '.toc', '.mds'};
  static const Set<String> _trackExtensions = {'.bin', '.img', '.raw', '.sub', '.wav', '.mdf'};

  /// Preferred native/modern ROM formats over compressed archives.
  static const Map<String, int> _formatBonus = {
    'm3u': 95,
    'chd': 90,
    'rvz': 90,
    'nsz': 85,
    'nsp': 82,
    'xci': 80,
    'cia': 82,
    '3ds': 80,
    'cci': 80,
    'nds': 80,
    'gba': 80,
    'gbc': 80,
    'gb': 80,
    'sfc': 80,
    'smc': 78,
    'nes': 80,
    'z64': 82,
    'n64': 78,
    'v64': 75,
    'md': 80,
    'gen': 80,
    'cso': 78,
    'iso': 76,
    'pbp': 76,
    'cue': 72,
    'gdi': 72,
    'wbfs': 75,
    'npdm': 85,
    'zip': 30,
    '7z': 25,
    'rar': 20,
  };

  static const List<({String label, List<String> tokens})> _regions = [
    (label: 'France', tokens: ['france', 'fr']),
    (label: 'Europe', tokens: ['europe', 'eur', 'eu', 'pal']),
    (label: 'World', tokens: ['world', 'wld']),
    (label: 'USA', tokens: ['usa', 'us', 'ntsc-u']),
    (label: 'Japan', tokens: ['japan', 'jpn', 'jp', 'ntsc-j']),
    (label: 'Germany', tokens: ['germany', 'ger', 'de']),
    (label: 'Spain', tokens: ['spain', 'spa', 'es']),
    (label: 'Italy', tokens: ['italy', 'ita', 'it']),
    (label: 'Korea', tokens: ['korea', 'kor', 'kr']),
    (label: 'Australia', tokens: ['australia', 'aus', 'au']),
    (label: 'UK', tokens: ['uk', 'united kingdom']),
    (label: 'Asia', tokens: ['asia']),
    (label: 'Brazil', tokens: ['brazil', 'bra', 'br']),
  ];

  /// Scans the current SQLite library and returns duplicate groups sorted by
  /// system and game title.
  static Future<List<DuplicateGameGroup>> scanLibrary({
    String preferredLanguageCode = 'en',
    Map<String, List<DatabaseGameModel>>? databaseOverride,
    Future<int> Function(String romPath)? fileSizeResolver,
  }) async {
    final db = databaseOverride ?? await GameRepository.loadDatabase();
    final resolveSize = fileSizeResolver ?? _measureFileSize;
    final groups = <DuplicateGameGroup>[];

    final sortedSystems = db.keys.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));

    for (final systemFolder in sortedSystems) {
      final rawGames = db[systemFolder];
      if (rawGames == null || rawGames.length < 2) continue;

      // Map each directory -> descriptor stems (`.cue`, `.gdi`, `.ccd`…) so
      // companion `.bin`/`.img`/`.raw` tracks in the same directory are never
      // flagged as duplicates of their own sheet file.
      final sheetsByDir = <String, Set<String>>{};
      for (final game in rawGames) {
        if (game.romPath.trim().isEmpty || game.filename.trim().isEmpty) {
          continue;
        }
        final ext = p.extension(game.filename).toLowerCase();
        if (_sheetExtensions.contains(ext)) {
          final dirKey = _normalizePathKey(p.dirname(game.romPath));
          sheetsByDir
              .putIfAbsent(dirKey, () => <String>{})
              .add(stripExtension(game.filename).toLowerCase());
        }
      }

      final entries = <_IndexedEntry>[];
      for (final game in rawGames) {
        if (game.romPath.trim().isEmpty || game.filename.trim().isEmpty) {
          continue;
        }
        // Never group Update / DLC packages with base titles.
        if (_addonToken.hasMatch(game.filename)) continue;

        final ext = p.extension(game.filename).toLowerCase();
        if (_trackExtensions.contains(ext)) {
          final dirKey = _normalizePathKey(p.dirname(game.romPath));
          final sheetStems = sheetsByDir[dirKey];
          final trackStem = stripExtension(game.filename).toLowerCase();
          if (sheetStems != null &&
              sheetStems.any(
                (s) => trackStem == s || trackStem.startsWith('$s (track'),
              )) {
            continue;
          }
        }

        final stem = stripExtension(game.filename);
        final discTag = _extractDiscTag(game.filename);
        final variantTag = _extractVariantTag(game.filename);
        final rawDisplay = _bestDisplayTitle(game, stem);
        final normalizedTitle = normalizeTitle(rawDisplay);
        final normalizedStem = normalizeTitle(stem);
        final exactStemKey = stem.trim().toLowerCase();
        final hashKey = _canonicalHash(game);
        final titleIdKey = _canonicalTitleId(game);
        final region = _extractRegion(game.filename);
        final format = _extractFormat(game.romPath, game.filename);
        final id = '$systemFolder::${game.romPath}::${game.filename}';

        entries.add(
          _IndexedEntry(
            id: id,
            systemFolder: systemFolder,
            systemLabel: _systemLabel(systemFolder, game),
            game: game,
            displayTitle: rawDisplay,
            discTag: discTag,
            variantTag: variantTag,
            hashKey: hashKey,
            titleIdKey: titleIdKey,
            exactStemKey: exactStemKey,
            normalizedTitle: normalizedTitle,
            normalizedStem: normalizedStem,
            filenameSequel: _extractSequelMarker(normalizedStem),
            format: format,
            region: region,
            keepScore: _computeKeepScore(
              game: game,
              format: format,
              region: region,
              preferredLanguageCode: preferredLanguageCode,
            ),
          ),
        );
      }

      if (entries.length < 2) continue;

      // Partition by (discTag, variantTag) so Disc 1 vs Disc 2, Side A vs Side B,
      // or Demo vs Retail are structurally unable to merge.
      final buckets = <String, List<_IndexedEntry>>{};
      for (final entry in entries) {
        final bucketKey = '${entry.discTag}|${entry.variantTag}';
        buckets.putIfAbsent(bucketKey, () => <_IndexedEntry>[]).add(entry);
      }

      for (final bucket in buckets.values) {
        if (bucket.length < 2) continue;
        final built = await _clusterBucket(
          bucket,
          resolveSize: resolveSize,
        );
        groups.addAll(built);
      }
    }

    groups.sort((a, b) {
      final sysCmp = a.systemLabel.toLowerCase().compareTo(
        b.systemLabel.toLowerCase(),
      );
      if (sysCmp != 0) return sysCmp;
      return a.title.toLowerCase().compareTo(b.title.toLowerCase());
    });
    return groups;
  }

  static Future<List<DuplicateGameGroup>> _clusterBucket(
    List<_IndexedEntry> bucket, {
    required Future<int> Function(String romPath) resolveSize,
  }) async {
    final n = bucket.length;
    final parent = List<int>.generate(n, (i) => i);
    final groupReasons = <int, DuplicateMatchReason>{};

    int find(int x) {
      while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
      }
      return x;
    }

    void unite(int a, int b, DuplicateMatchReason reason) {
      final ra = find(a);
      final rb = find(b);
      if (ra == rb) {
        final cur = groupReasons[ra];
        if (cur == null || reason.index < cur.index) {
          groupReasons[ra] = reason;
        }
        return;
      }
      parent[rb] = ra;
      final existingA = groupReasons[ra];
      final existingB = groupReasons[rb];
      var best = reason;
      if (existingA != null && existingA.index < best.index) best = existingA;
      if (existingB != null && existingB.index < best.index) best = existingB;
      groupReasons[ra] = best;
    }

    // 1. Exact ROM hash (`ssHash` or `raHash`).
    final byHash = <String, int>{};
    for (var i = 0; i < n; i++) {
      final h = bucket[i].hashKey;
      if (h.isEmpty) continue;
      final prev = byHash[h];
      if (prev != null) {
        unite(prev, i, DuplicateMatchReason.sameHash);
      } else {
        byHash[h] = i;
      }
    }

    // 2. Exact platform Title ID (Switch, Switch 2, 3DS, PS3, Wii/GC…).
    final byTitleId = <String, int>{};
    for (var i = 0; i < n; i++) {
      final tid = bucket[i].titleIdKey;
      if (tid.isEmpty) continue;
      final prev = byTitleId[tid];
      if (prev != null) {
        unite(prev, i, DuplicateMatchReason.sameTitleId);
      } else {
        byTitleId[tid] = i;
      }
    }

    // 3. Exact same file stem (same name in different folders or formats, e.g.
    //    `Zelda.zip` + `Zelda.gba`).
    final byStem = <String, int>{};
    for (var i = 0; i < n; i++) {
      final stem = bucket[i].exactStemKey;
      if (stem.isEmpty) continue;
      final prev = byStem[stem];
      if (prev != null) {
        unite(prev, i, DuplicateMatchReason.sameFile);
      } else {
        byStem[stem] = i;
      }
    }

    // 4. Same normalized game title inside the same system.
    final byTitle = <String, List<int>>{};
    for (var i = 0; i < n; i++) {
      final t = bucket[i].normalizedTitle;
      if (t.length < 2 || _ignoredGenericTitles.contains(t)) continue;
      final existing = byTitle.putIfAbsent(t, () => <int>[]);
      for (final prev in existing) {
        if (_areTitleCompatible(bucket[prev], bucket[i])) {
          unite(prev, i, DuplicateMatchReason.sameTitle);
          break;
        }
      }
      existing.add(i);
    }

    // Collect clusters with >= 2 copies.
    final clusters = <int, List<_IndexedEntry>>{};
    for (var i = 0; i < n; i++) {
      final root = find(i);
      clusters.putIfAbsent(root, () => <_IndexedEntry>[]).add(bucket[i]);
    }

    final result = <DuplicateGameGroup>[];
    for (final entry in clusters.entries) {
      final members = entry.value;
      if (members.length < 2) continue;

      final sized = <DuplicateGameCandidate>[];
      for (final m in members) {
        final size = await resolveSize(m.game.romPath);
        sized.add(
          DuplicateGameCandidate(
            id: m.id,
            systemFolderName: m.systemFolder,
            systemLabel: m.systemLabel,
            game: m.game,
            displayTitle: m.displayTitle,
            formatLabel: m.format.toUpperCase(),
            regionLabel: m.region,
            sizeBytes: size,
            keepScore: m.keepScore,
          ),
        );
      }

      // Sort best-to-keep first (highest score, then largest valid file, then
      // shortest clean path for full determinism).
      sized.sort((a, b) {
        final scoreCmp = b.keepScore.compareTo(a.keepScore);
        if (scoreCmp != 0) return scoreCmp;
        final sizeCmp = b.sizeBytes.compareTo(a.sizeBytes);
        if (sizeCmp != 0) return sizeCmp;
        final pathLenCmp = a.game.romPath.length.compareTo(
          b.game.romPath.length,
        );
        if (pathLenCmp != 0) return pathLenCmp;
        return a.game.romPath.compareTo(b.game.romPath);
      });

      final best = sized.first;
      final reason = groupReasons[entry.key] ?? DuplicateMatchReason.sameTitle;
      result.add(
        DuplicateGameGroup(
          id: '${best.systemFolderName}::${best.id}',
          systemFolderName: best.systemFolderName,
          systemLabel: best.systemLabel,
          title: best.displayTitle,
          reason: reason,
          candidates: List<DuplicateGameCandidate>.unmodifiable(sized),
          recommendedKeepId: best.id,
        ),
      );
    }
    return result;
  }

  /// Guards against mis-scraped titles merging two distinct sequels (e.g.
  /// `Game 2.gba` and `Game 3.gba` both scraped under `Game`).
  static bool _areTitleCompatible(_IndexedEntry a, _IndexedEntry b) {
    if (a.filenameSequel.isNotEmpty &&
        b.filenameSequel.isNotEmpty &&
        a.filenameSequel != b.filenameSequel) {
      return false;
    }
    // If both carry a distinct platform Title ID, treat them as distinct unless
    // they are clearly regional variants of the same game? Wait: regional
    // variants of Switch/3DS/PS3 DO have different Title IDs (e.g. BLUS vs BLES),
    // so Title ID mismatch is expected for region duplicates — allow it!
    return true;
  }

  /// Safely deletes [selectedIds] across [groups].
  ///
  /// Protections enforced at deletion time:
  /// - At least one copy per group is ALWAYS kept (never deletes all copies of
  ///   a group even if callers pass all IDs).
  /// - Never deletes a physical file on disk if a kept copy points to the same
  ///   normalized path (removes only the redundant DB row if ever encountered).
  /// - Preserves shared scraped media whenever a kept copy in the same system
  ///   shares the same stripped file stem.
  /// - On iOS PS3, deleting a duplicate ISO when another kept copy shares the
  ///   same RPCS3 `titleId` removes only the ISO + disc key and keeps the RPCS3
  ///   installation intact.
  /// - Saves and save states are never touched.
  static Future<DuplicateDeletionResult> deleteSelected({
    required List<DuplicateGameGroup> groups,
    required Set<String> selectedIds,
    FileProvider? fileProvider,
    void Function(int done, int total)? onProgress,
  }) async {
    final toDelete = <({
      DuplicateGameGroup group,
      DuplicateGameCandidate candidate,
      List<DuplicateGameCandidate> keptInGroup,
    })>[];

    for (final group in groups) {
      final kept = <DuplicateGameCandidate>[];
      final picked = <DuplicateGameCandidate>[];
      for (final c in group.candidates) {
        if (selectedIds.contains(c.id)) {
          picked.add(c);
        } else {
          kept.add(c);
        }
      }
      if (picked.isEmpty) continue;
      // Hard invariant: at least one copy must stay kept in every group.
      if (kept.isEmpty) {
        final rescue = picked.removeAt(0);
        kept.add(rescue);
      }
      for (final candidate in picked) {
        toDelete.add((group: group, candidate: candidate, keptInGroup: kept));
      }
    }

    var deletedCount = 0;
    var freedBytes = 0;
    final affectedSystems = <String>{};
    final failures = <String>[];
    final total = toDelete.length;

    for (var i = 0; i < total; i++) {
      final item = toDelete[i];
      final candidate = item.candidate;
      final game = candidate.game;
      final systemFolder = candidate.systemFolderName;
      final appSystemId = game.appSystemId ?? systemFolder;

      try {
        final normPath = _normalizePathKey(game.romPath);
        final sharesPhysicalPathWithKept = item.keptInGroup.any(
          (k) => _normalizePathKey(k.game.romPath) == normPath,
        );

        final delStem = stripExtension(game.filename).toLowerCase();
        final sharesMediaWithKept = item.keptInGroup.any(
          (k) => stripExtension(k.game.filename).toLowerCase() == delStem,
        );

        final delTitleId = _canonicalTitleId(game);
        final ps3IsoWithKeptSameTitle = Platform.isIOS &&
            systemFolder.toLowerCase() == 'ps3' &&
            !Rpcs3LibraryService.isVirtualLibraryPath(game.romPath) &&
            delTitleId.isNotEmpty &&
            item.keptInGroup.any(
              (k) => _canonicalTitleId(k.game) == delTitleId,
            );

        if (sharesPhysicalPathWithKept) {
          // Only remove the duplicate database row; keep the file untouched.
          await SqliteService.deleteGame(
            appSystemId,
            game.filename,
            romPath: game.romPath,
          );
        } else if (ps3IsoWithKeptSameTitle) {
          // Remove only the extra disc ISO + disc key while keeping RPCS3's
          // installed game intact.
          final removed = await Rpcs3LibraryFileDeletion.removeOriginal(
            game.romPath,
            null,
          );
          if (!removed) {
            throw FileSystemException(
              'Could not delete duplicate PS3 disc image',
              game.romPath,
            );
          }
          await SqliteService.deleteGame(
            appSystemId,
            game.filename,
            romPath: game.romPath,
          );
        } else {
          await GameRepository.deleteGame(
            appSystemId: appSystemId,
            filename: game.filename,
            systemFolderName: systemFolder,
            romBaseName: game.filename,
            romPath: game.romPath,
            fileProvider: fileProvider,
            deleteScrapedMedia: !sharesMediaWithKept,
          );
        }

        deletedCount++;
        if (!sharesPhysicalPathWithKept && candidate.sizeBytes > 0) {
          freedBytes += candidate.sizeBytes;
        }
        affectedSystems.add(systemFolder.toLowerCase());
      } catch (error, stack) {
        _log.e(
          'DuplicateGameCleaner: failed to delete ${game.filename} ($systemFolder)',
          error: error,
          stackTrace: stack,
        );
        failures.add('${game.filename}: $error');
      }

      onProgress?.call(i + 1, total);
    }

    return DuplicateDeletionResult(
      deletedCount: deletedCount,
      freedBytes: freedBytes,
      affectedSystems: affectedSystems,
      failures: failures,
    );
  }

  /// Formats a byte count cleanly for UI labels (e.g. `14.5 MB`, `1.24 GB`).
  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var value = bytes.toDouble();
    var unitIndex = 0;
    while (value >= 1000 && unitIndex < units.length - 1) {
      value /= 1000;
      unitIndex++;
    }
    final formatted = unitIndex == 0
        ? value.toStringAsFixed(0)
        : (value >= 100
              ? value.toStringAsFixed(0)
              : value.toStringAsFixed(1));
    return '$formatted ${units[unitIndex]}';
  }

  /// Strips the final extension from a filename (ignoring leading dots).
  static String stripExtension(String filename) {
    final base = p.basename(filename);
    final dot = base.lastIndexOf('.');
    if (dot <= 0) return base;
    return base.substring(0, dot);
  }

  /// Normalizes a game title for duplicate matching: removes parenthesized /
  /// bracketed tags (regions, revisions, dump flags), folds common Latin
  /// accents, handles trailing articles (`, The`), and collapses punctuation
  /// while keeping sequel numbers and subtitles intact.
  static String normalizeTitle(String raw) {
    var text = raw.trim();
    if (text.isEmpty) return '';
    text = text.replaceAll(_bracketedGroups, ' ');
    text = _foldAccents(text.toLowerCase());
    // Convert "Legend of Zelda, The" -> "the legend of zelda" -> strip leading
    // "the " so both "The Legend of Zelda" and "Legend of Zelda, The" match.
    text = text.replaceFirst(RegExp(r',\s*(the|a|an|le|la|les)\s*$'), '');
    text = text.replaceAll('&', ' and ');
    text = text.replaceAll(_nonAlnum, ' ').trim();
    text = text.replaceFirst(RegExp(r'^the\s+'), '');
    return text.trim();
  }

  static String _foldAccents(String input) {
    const replacements = {
      'à': 'a',
      'á': 'a',
      'â': 'a',
      'ã': 'a',
      'ä': 'a',
      'å': 'a',
      'æ': 'ae',
      'ç': 'c',
      'è': 'e',
      'é': 'e',
      'ê': 'e',
      'ë': 'e',
      'ì': 'i',
      'í': 'i',
      'î': 'i',
      'ï': 'i',
      'ñ': 'n',
      'ò': 'o',
      'ó': 'o',
      'ô': 'o',
      'õ': 'o',
      'ö': 'o',
      'ø': 'o',
      'œ': 'oe',
      'ù': 'u',
      'ú': 'u',
      'û': 'u',
      'ü': 'u',
      'ý': 'y',
      'ÿ': 'y',
      'ß': 'ss',
    };
    final out = StringBuffer();
    for (final codeUnit in input.runes) {
      final ch = String.fromCharCode(codeUnit);
      out.write(replacements[ch] ?? ch);
    }
    return out.toString();
  }

  static String _extractDiscTag(String filename) {
    final disc = _discToken.firstMatch(filename);
    if (disc != null) return 'disc:${disc.group(1)}';
    final side = _sideToken.firstMatch(filename);
    if (side != null) return 'side:${side.group(1)!.toLowerCase()}';
    return '';
  }

  static String _extractVariantTag(String filename) {
    final m = _variantToken.firstMatch(filename);
    if (m == null) return '';
    return m.group(1)!.toLowerCase();
  }

  static String _extractSequelMarker(String normalizedStem) {
    final m = _trailingNumber.firstMatch(normalizedStem);
    return m == null ? '' : m.group(1)!;
  }

  static String _bestDisplayTitle(DatabaseGameModel game, String stem) {
    for (final candidate in [
      game.realName,
      game.screenscraperRealName,
      game.titleName,
    ]) {
      final trimmed = candidate?.trim() ?? '';
      if (trimmed.isNotEmpty) return trimmed;
    }
    final cleaned = stem.replaceAll(_bracketedGroups, ' ').replaceAll(
      RegExp(r'\s{2,}'),
      ' ',
    ).trim();
    return cleaned.isNotEmpty ? cleaned : stem;
  }

  static String _systemLabel(String systemFolder, DatabaseGameModel game) {
    final short = game.systemShortName?.trim() ?? '';
    if (short.isNotEmpty) return short;
    final real = game.systemRealName?.trim() ?? '';
    if (real.isNotEmpty) return real;
    return systemFolder.toUpperCase();
  }

  static String _canonicalHash(DatabaseGameModel game) {
    final ss = game.ssHash?.trim().toLowerCase() ?? '';
    if (ss.length >= 8) return 'ss:$ss';
    final ra = game.raHash?.trim().toLowerCase() ?? '';
    if (ra.length >= 8) return 'ra:$ra';
    return '';
  }

  static String _canonicalTitleId(DatabaseGameModel game) {
    final tid = game.titleId?.trim().toUpperCase() ?? '';
    if (tid.length >= 4) return tid;
    if (Rpcs3LibraryService.isVirtualLibraryPath(game.romPath)) {
      final parsed = Uri.tryParse(game.romPath)?.queryParameters['title-id'];
      if (parsed != null && parsed.trim().isNotEmpty) {
        return parsed.trim().toUpperCase();
      }
    }
    return '';
  }

  static String _extractFormat(String romPath, String filename) {
    if (Rpcs3LibraryService.isVirtualLibraryPath(romPath)) return 'ps3';
    final ext = p.extension(filename).toLowerCase();
    if (ext.startsWith('.')) return ext.substring(1);
    return '';
  }

  static String _extractRegion(String filename) {
    final lower = filename.toLowerCase();
    final brackets = _bracketedGroups.allMatches(lower).map((m) => m.group(0)!);
    for (final group in brackets) {
      final inner = group.substring(1, group.length - 1);
      final parts = inner
          .split(RegExp(r'[,+/&]'))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty);
      for (final reg in _regions) {
        for (final part in parts) {
          if (reg.tokens.contains(part)) return reg.label;
        }
      }
    }
    return '';
  }

  static int _computeKeepScore({
    required DatabaseGameModel game,
    required String format,
    required String region,
    required String preferredLanguageCode,
  }) {
    var score = 0;
    if (game.isFavorite) score += 1000;
    final playSeconds = game.playTime ?? 0;
    if (playSeconds > 0 || game.lastPlayed != null) {
      score += 500 + (playSeconds ~/ 60).clamp(0, 300);
    }
    if ((game.realName?.trim().isNotEmpty ?? false) ||
        (game.screenscraperRealName?.trim().isNotEmpty ?? false)) {
      score += 120;
    }
    if (game.idRa != null && game.idRa! > 0) score += 40;

    if (Rpcs3LibraryService.isVirtualLibraryPath(game.romPath)) {
      score += 110;
    } else {
      score += _formatBonus[format] ?? 50;
    }

    score += _regionBonus(region, preferredLanguageCode);

    final rev = _revisionToken.firstMatch(game.filename);
    if (rev != null) {
      final numRev = int.tryParse(rev.group(1) ?? '');
      if (numRev != null) {
        score += (numRev * 8).clamp(5, 30);
      } else {
        score += 12;
      }
    }
    return score;
  }

  static int _regionBonus(String region, String lang) {
    if (region.isEmpty) return 0;
    final code = lang.toLowerCase();
    final order = switch (code) {
      'fr' => ['France', 'Europe', 'World', 'USA', 'Japan'],
      'de' => ['Germany', 'Europe', 'World', 'USA', 'Japan'],
      'es' => ['Spain', 'Europe', 'World', 'USA', 'Japan'],
      'it' => ['Italy', 'Europe', 'World', 'USA', 'Japan'],
      'pt' => ['Brazil', 'Europe', 'World', 'USA', 'Japan'],
      'ja' => ['Japan', 'World', 'Asia', 'USA', 'Europe'],
      'ko' => ['Korea', 'Asia', 'World', 'Japan', 'USA'],
      'zh' || 'zh_hant' => ['Asia', 'World', 'Japan', 'USA', 'Europe'],
      _ => ['USA', 'World', 'Europe', 'UK', 'Australia', 'Japan'],
    };
    final idx = order.indexOf(region);
    if (idx < 0) return 5;
    return 45 - idx * 8;
  }

  static String _normalizePathKey(String raw) {
    final uri = Uri.tryParse(raw);
    final normalized =
        (uri != null && uri.scheme == 'file') ? uri.toFilePath() : raw;
    return p.normalize(normalized).toLowerCase();
  }

  static Future<int> _measureFileSize(String romPath) async {
    try {
      final uri = Uri.tryParse(romPath);
      if (uri != null && uri.hasScheme && uri.scheme != 'file') return 0;
      final filePath =
          (uri != null && uri.scheme == 'file') ? uri.toFilePath() : romPath;
      if (filePath.isEmpty) return 0;
      final file = File(filePath);
      if (await file.exists()) {
        return await file.length();
      }
    } catch (_) {
      // Unreachable security-scoped paths or directories simply report 0.
    }
    return 0;
  }
}

class _IndexedEntry {
  const _IndexedEntry({
    required this.id,
    required this.systemFolder,
    required this.systemLabel,
    required this.game,
    required this.displayTitle,
    required this.discTag,
    required this.variantTag,
    required this.hashKey,
    required this.titleIdKey,
    required this.exactStemKey,
    required this.normalizedTitle,
    required this.normalizedStem,
    required this.filenameSequel,
    required this.format,
    required this.region,
    required this.keepScore,
  });

  final String id;
  final String systemFolder;
  final String systemLabel;
  final DatabaseGameModel game;
  final String displayTitle;
  final String discTag;
  final String variantTag;
  final String hashKey;
  final String titleIdKey;
  final String exactStemKey;
  final String normalizedTitle;
  final String normalizedStem;
  final String filenameSequel;
  final String format;
  final String region;
  final int keepScore;
}
