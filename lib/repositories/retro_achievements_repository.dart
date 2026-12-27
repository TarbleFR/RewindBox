import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../data/datasources/sqlite_service.dart';
import '../models/database_game_model.dart';
import '../models/retro_achievements_dashboard_models.dart';
import '../models/retro_achievements_session.dart';
import '../services/ra_catalogue_service.dart';
import '../services/retro_achievements_service.dart';

/// Compact game entry returned by title searches against `app_ra_game_list`.
class RaGameListEntry {
  const RaGameListEntry({
    required this.gameId,
    required this.title,
    required this.consoleId,
    required this.consoleName,
    this.numAchievements = 0,
    this.points = 0,
    this.hashCount = 0,
  });

  final int gameId;
  final String title;
  final int consoleId;
  final String consoleName;
  final int numAchievements;
  final int points;
  final int hashCount;
}

/// Repository for RetroAchievements data access.
class RetroAchievementsRepository {
  // Lives in the existing application database. Native engine preferences are
  // migration inputs only; they are never another source of session policy.
  static Future<DatabaseAdapter> _sessionDatabase() async {
    final db = await SqliteService.getDatabase();
    await db.execute('''CREATE TABLE IF NOT EXISTS ra_session_settings (
      id INTEGER PRIMARY KEY CHECK(id = 1),
      enabled INTEGER NOT NULL DEFAULT 0,
      hardcore INTEGER NOT NULL DEFAULT 0,
      migration_version INTEGER NOT NULL DEFAULT 0
    )''');
    return db;
  }

  static Future<RetroAchievementsPreferences> loadSessionPreferences() async {
    final db = await _sessionDatabase();
    final rows = await db.query('ra_session_settings', where: 'id = ?', whereArgs: [1]);
    return rows.isEmpty ? const RetroAchievementsPreferences()
        : RetroAchievementsPreferences.fromRow(rows.first);
  }

  static Future<void> saveSessionPreferences(RetroAchievementsPreferences preferences) async {
    final db = await _sessionDatabase();
    await db.rawInsert('''INSERT INTO ra_session_settings (id, enabled, hardcore, migration_version)
      VALUES (1, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET
      enabled = excluded.enabled, hardcore = excluded.hardcore,
      migration_version = excluded.migration_version''',
      [preferences.enabled ? 1 : 0, preferences.hardcore ? 1 : 0, preferences.migrationVersion]);
  }

  static const String _raApiKeyStorageKey = 'ra_api_key';
  // Do not let a transient Android Keystore error erase credentials. This can
  // happen during cold boot on some launchers, and the default resetOnError
  // behaviour turns a temporary read failure into a permanent logout.
  static const FlutterSecureStorage _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(resetOnError: false, migrateWithBackup: true),
    // NeoStation's macOS builds are also distributed outside the App Store.
    // The classic Keychain remains encrypted by macOS without requiring the
    // restricted Keychain Sharing entitlement used by the data-protection
    // Keychain, so ad-hoc-signed builds can persist the API key securely.
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );

  /// Returns local ROM counts: total and RA-compatible (has ra_hash).
  static Future<({int totalRoms, int raCompatibleRoms})>
  getLocalRomStats() async {
    final db = await SqliteService.getDatabase();

    final totalResult = await db.rawQuery(
      'SELECT COUNT(*) as total FROM user_roms',
    );
    final compatibleResult = await db.rawQuery('''
      SELECT COUNT(*) as compatible
      FROM user_roms
      WHERE ra_hash IS NOT NULL AND ra_hash != ''
    ''');

    return (
      totalRoms:
          int.tryParse(totalResult.first['total']?.toString() ?? '0') ?? 0,
      raCompatibleRoms:
          int.tryParse(
            compatibleResult.first['compatible']?.toString() ?? '0',
          ) ??
          0,
    );
  }

  /// Returns the persisted RA username, or null if not set.
  static Future<String?> getRAUser() async {
    final config = await SqliteService.getUserConfig();
    final value = config?['ra_user']?.toString();
    return (value != null && value.isNotEmpty) ? value : null;
  }

  /// Persists the RA username.
  static Future<void> saveRAUser(String username) =>
      SqliteService.updateRAUser(username);

  /// Persists the RA API key securely.
  static Future<void> saveRAApiKey(String apiKey) async {
    await _storage.write(key: _raApiKeyStorageKey, value: apiKey);
  }

  /// Returns the persisted RA API key, or null if not set.
  static Future<String?> getRAApiKey() async {
    return _storage.read(key: _raApiKeyStorageKey);
  }

  /// Clears the stored RA API key.
  static Future<void> clearRAApiKey() async {
    await _storage.delete(key: _raApiKeyStorageKey);
  }

  /// Clears the stored RA username.
  static Future<void> clearRAUser() async {
    final db = await SqliteService.getDatabase();
    await db.update('user_config', {'ra_user': null});
  }

  // ── ROM RA hash operations ────────────────────────────────────────────────

  static Future<String?> getRomRaHash(String romPath) =>
      SqliteService.getRomRaHash(romPath);

  static Future<void> updateRomRaHash(String romPath, String hash) =>
      SqliteService.updateRomRaHash(romPath, hash);

  static Future<void> updateRomRaGameId(String romPath, int? gameId) async {
    final db = await SqliteService.getDatabase();
    await db.rawUpdate('UPDATE user_roms SET id_ra = ? WHERE rom_path = ?', [
      gameId,
      romPath,
    ]);
  }

  // ── Game ID lookups (for RA game matching) ────────────────────────────────

  /// Clears the cached RetroAchievements hash -> game_id lookups.
  static void clearHashLookupCache() =>
      SqliteService.clearRetroAchievementsHashCache();

  /// Resolves RA game_id by MD5 hash and console ID string.
  static Future<int?> getGameIdByHash(String raHash, String raConsoleId) =>
      SqliteService.getRetroAchievementsGameIdByHash(raHash, raConsoleId);

  static Future<void> _ensureCatalogueSyncTable(DatabaseExecutorAdapter db) =>
      db.execute('''CREATE TABLE IF NOT EXISTS ra_catalogue_sync (
        console_id INTEGER PRIMARY KEY,
        refreshed_at INTEGER NOT NULL,
        game_count INTEGER NOT NULL DEFAULT 0,
        hash_count INTEGER NOT NULL DEFAULT 0
      )''');

  /// Lists distinct RetroAchievements console IDs present in the user's ROM
  /// library (expanded with canonical sister consoles) and their last sync time.
  static Future<List<RaLibraryConsoleSync>> getLibraryRaConsoles() async {
    final db = await SqliteService.getDatabase();
    await _ensureCatalogueSyncTable(db);
    final rows = await db.rawQuery('''
      SELECT DISTINCT s.ra_id AS console_id, sync.refreshed_at AS refreshed_at
      FROM user_roms ur
      JOIN app_systems s ON ur.app_system_id = s.id
      LEFT JOIN ra_catalogue_sync sync ON sync.console_id = s.ra_id
      WHERE s.ra_id IS NOT NULL AND s.ra_id > 0
      ORDER BY s.ra_id ASC
    ''');
    final syncMap = <int, DateTime?>{};
    final result = <RaLibraryConsoleSync>[];
    for (final row in rows) {
      final cid = int.tryParse(row['console_id']?.toString() ?? '') ?? 0;
      if (cid <= 0) continue;
      final ts = int.tryParse(row['refreshed_at']?.toString() ?? '');
      final refreshedAt = ts != null && ts > 0
          ? DateTime.fromMillisecondsSinceEpoch(ts, isUtc: true)
          : null;
      syncMap[cid] = refreshedAt;
      result.add(RaLibraryConsoleSync(consoleId: cid, refreshedAt: refreshedAt));
    }
    final existing = syncMap.keys.toSet();
    final extras = <int>{};
    for (final cid in existing) {
      for (final sister in RetroAchievementsService.relatedConsoleIds(cid)) {
        if (sister > 0 && !existing.contains(sister)) extras.add(sister);
      }
    }
    if (extras.isNotEmpty) {
      final placeholders = List.filled(extras.length, '?').join(',');
      final extraRows = await db.rawQuery(
        'SELECT console_id, refreshed_at FROM ra_catalogue_sync WHERE console_id IN ($placeholders)',
        extras.toList(),
      );
      final extraTimes = <int, DateTime?>{
        for (final r in extraRows)
          (int.tryParse(r['console_id']?.toString() ?? '') ?? 0): () {
            final ts = int.tryParse(r['refreshed_at']?.toString() ?? '');
            return ts != null && ts > 0
                ? DateTime.fromMillisecondsSinceEpoch(ts, isUtc: true)
                : null;
          }(),
      };
      for (final cid in extras) {
        result.add(
          RaLibraryConsoleSync(consoleId: cid, refreshedAt: extraTimes[cid]),
        );
      }
    }
    return result;
  }

  /// Atomically replaces one console's entries in `app_ra_game_list`.
  static Future<void> replaceRaCatalogue(
    int consoleId,
    List<RaCatalogueEntry> entries,
    DateTime refreshedAt,
  ) async {
    final db = await SqliteService.getDatabase();
    var hashCount = 0;
    await db.transaction((txn) async {
      await _ensureCatalogueSyncTable(txn);
      await txn.execute('DELETE FROM app_ra_game_list WHERE console_id = ?', [
        consoleId,
      ]);
      for (final entry in entries) {
        for (final hash in entry.hashes) {
          hashCount++;
          await txn.rawInsert(
            '''INSERT INTO app_ra_game_list (
              game_id, title, console_id, console_name, image_icon,
              num_achievements, num_leaderboards, points, date_modified,
              forum_topic_id, hash
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
            [
              entry.gameId,
              entry.title,
              consoleId,
              entry.consoleName,
              entry.imageIcon,
              entry.numAchievements,
              entry.numLeaderboards,
              entry.points,
              entry.dateModified,
              entry.forumTopicId,
              hash,
            ],
          );
        }
      }
      await txn.rawInsert(
        '''INSERT INTO ra_catalogue_sync (console_id, refreshed_at, game_count, hash_count)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(console_id) DO UPDATE SET
          refreshed_at = excluded.refreshed_at,
          game_count = excluded.game_count,
          hash_count = excluded.hash_count''',
        [
          consoleId,
          refreshedAt.toUtc().millisecondsSinceEpoch,
          entries.length,
          hashCount,
        ],
      );
    });
    await SqliteService.recordLiveRaCatalogueSync(
      '$consoleId:${refreshedAt.toUtc().millisecondsSinceEpoch}:$hashCount',
    );
    clearHashLookupCache();
  }

  /// Most recent successful live catalogue sync timestamp, or null if never synced.
  static Future<DateTime?> getCatalogueLastSync() async {
    final db = await SqliteService.getDatabase();
    await _ensureCatalogueSyncTable(db);
    final rows = await db.rawQuery(
      'SELECT MAX(refreshed_at) AS latest FROM ra_catalogue_sync',
    );
    if (rows.isEmpty) return null;
    final ts = int.tryParse(rows.first['latest']?.toString() ?? '');
    if (ts == null || ts <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(ts, isUtc: true);
  }

  /// Strips diacritics, leading "the ", punctuation and extra spaces for fuzzy
  /// title matching.
  static String normalizeSearchTitle(String value) {
    var s = value.toLowerCase();
    const accents = {
      'à': 'a', 'á': 'a', 'â': 'a', 'ã': 'a', 'ä': 'a', 'å': 'a',
      'è': 'e', 'é': 'e', 'ê': 'e', 'ë': 'e',
      'ì': 'i', 'í': 'i', 'î': 'i', 'ï': 'i',
      'ò': 'o', 'ó': 'o', 'ô': 'o', 'õ': 'o', 'ö': 'o',
      'ù': 'u', 'ú': 'u', 'û': 'u', 'ü': 'u',
      'ý': 'y', 'ÿ': 'y', 'ñ': 'n', 'ç': 'c', 'œ': 'oe', 'æ': 'ae',
    };
    accents.forEach((k, v) => s = s.replaceAll(k, v));
    s = s
        .replaceAll(RegExp(r'\([^)]*\)'), ' ')
        .replaceAll(RegExp(r'\[[^\]]*\]'), ' ')
        .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (s.startsWith('the ')) s = s.substring(4);
    return s;
  }

  /// Searches `app_ra_game_list` for [query] in [consoleId] and its canonical
  /// sister consoles. Base games are ordered ahead of hacks and subsets.
  static Future<List<RaGameListEntry>> searchRaGamesByTitle(
    String consoleId,
    String query, {
    int limit = 40,
  }) async {
    final parsedConsole = int.tryParse(consoleId);
    if (parsedConsole == null || parsedConsole <= 0) return const [];
    final consoles = RetroAchievementsService.relatedConsoleIds(parsedConsole);
    final placeholders = List.filled(consoles.length, '?').join(',');
    final normalized = normalizeSearchTitle(query);
    final tokens = normalized
        .split(' ')
        .where((t) => t.isNotEmpty)
        .toList(growable: false);
    final db = await SqliteService.getDatabase();

    final whereParts = <String>['g.console_id IN ($placeholders)'];
    final args = <Object?>[...consoles];
    if (tokens.isNotEmpty) {
      for (final token in tokens.take(6)) {
        whereParts.add('LOWER(g.title) LIKE ?');
        args.add('%$token%');
      }
    }
    final preferHack = normalized.contains('hack');
    args.addAll([
      preferHack ? 1 : 0,
      preferHack ? 1 : 0,
      preferHack ? 1 : 0,
      limit,
    ]);

    final rows = await db.rawQuery('''
      SELECT
        g.game_id,
        MAX(g.title) AS title,
        g.console_id,
        MAX(g.console_name) AS console_name,
        MAX(g.num_achievements) AS num_achievements,
        MAX(g.points) AS points,
        COUNT(*) AS hash_count
      FROM app_ra_game_list g
      WHERE ${whereParts.join(' AND ')}
      GROUP BY g.game_id, g.console_id
      ORDER BY
        CASE
          WHEN ? = 1 AND MAX(g.title) LIKE '~Hack~%' THEN 0
          WHEN ? = 1 THEN 1
          WHEN ? = 0 AND MAX(g.title) LIKE '~Hack~%' THEN 1
          ELSE 0
        END,
        CASE WHEN MAX(g.title) LIKE '%[Subset%' THEN 1 ELSE 0 END,
        LENGTH(MAX(g.title)) ASC,
        MAX(g.title) ASC
      LIMIT ?
    ''', args);

    return rows
        .map(
          (row) => RaGameListEntry(
            gameId: int.tryParse(row['game_id']?.toString() ?? '0') ?? 0,
            title: row['title']?.toString() ?? '',
            consoleId: int.tryParse(row['console_id']?.toString() ?? '0') ?? 0,
            consoleName: row['console_name']?.toString() ?? '',
            numAchievements:
                int.tryParse(row['num_achievements']?.toString() ?? '0') ?? 0,
            points: int.tryParse(row['points']?.toString() ?? '0') ?? 0,
            hashCount: int.tryParse(row['hash_count']?.toString() ?? '0') ?? 0,
          ),
        )
        .where((e) => e.gameId > 0)
        .toList(growable: false);
  }

  /// Non-binding title suggestion when a ROM's hash is not recognized.
  static Future<({int gameId, String title, int numAchievements})?>
  findCandidateGameByTitle(String systemFolderName, String rawTitle) async {
    final cleaned = rawTitle.contains('.')
        ? rawTitle.substring(0, rawTitle.lastIndexOf('.'))
        : rawTitle;
    final normalized = normalizeSearchTitle(cleaned);
    if (normalized.length < 3) return null;

    final db = await SqliteService.getDatabase();
    final sysRows = await db.rawQuery(
      'SELECT ra_id FROM app_systems WHERE folder_name = ? LIMIT 1',
      [systemFolderName],
    );
    int? cid = sysRows.isEmpty
        ? null
        : int.tryParse(sysRows.first['ra_id']?.toString() ?? '');
    cid ??= RetroAchievementsService.getConsoleIdForSystem(systemFolderName);
    if (cid == null || cid <= 0) return null;

    final matches = await searchRaGamesByTitle(cid.toString(), cleaned, limit: 8);
    if (matches.isEmpty) return null;
    for (final entry in matches) {
      if (normalizeSearchTitle(entry.title) == normalized) {
        return (
          gameId: entry.gameId,
          title: entry.title,
          numAchievements: entry.numAchievements,
        );
      }
    }
    final first = matches.first;
    return (
      gameId: first.gameId,
      title: first.title,
      numAchievements: first.numAchievements,
    );
  }

  // ── ROM RA-data update ─────────────────────────────────────────────────────

  /// Finds a matching entry in app_ra_game_list by [consoleName] LIKE and
  /// [titleLikePattern] LIKE. Normal games are preferred over subsets and
  /// hacks, unless [preferHackMatches] is true. Returns {hash, gameId} or null.
  static Future<({String hash, int? gameId})?> findRAHashByConsoleName(
    String consoleName,
    String titleLikePattern, {
    bool preferHackMatches = false,
  }) async {
    final db = await SqliteService.getDatabase();
    final results = await db.rawQuery(
      '''
      SELECT hash, game_id
      FROM app_ra_game_list
      WHERE console_name LIKE ? AND title LIKE ?
      ORDER BY
        CASE
          WHEN ? = 1 AND title LIKE '~Hack~%' THEN 0
          WHEN ? = 1 THEN 1
          WHEN ? = 0 AND title LIKE '~Hack~%' THEN 1
          ELSE 0
        END,
        CASE WHEN title LIKE '%[Subset%' THEN 1 ELSE 0 END,
        LENGTH(title) ASC,
        title ASC
      LIMIT 1
      ''',
      [
        '%$consoleName%',
        titleLikePattern,
        preferHackMatches ? 1 : 0,
        preferHackMatches ? 1 : 0,
        preferHackMatches ? 1 : 0,
      ],
    );
    if (results.isEmpty) return null;
    return (
      hash: results.first['hash'].toString(),
      gameId: int.tryParse(results.first['game_id']?.toString() ?? ''),
    );
  }

  /// Updates user_roms ra_hash and id_ra for a ROM identified by [filename] and [systemId].
  static Future<void> updateRomRAData(
    String filename,
    String systemId,
    String hash,
    int? gameId,
  ) async {
    final db = await SqliteService.getDatabase();
    await db.rawUpdate(
      'UPDATE user_roms SET ra_hash = ?, id_ra = ? WHERE filename = ? AND app_system_id = ?',
      [hash, gameId, filename, systemId],
    );
  }

  // ── Game ID lookups (for RA game matching) ────────────────────────────────

  /// Finds RA game_id by exact MD5 hash match in app_ra_game_list.
  /// Returns null (not found) or the game_id.
  static Future<int?> findGameIdByHash(String md5Hash) =>
      SqliteService.findRetroAchievementsGameIdByHash(md5Hash);

  /// Finds RA game_id by filename for a system, using exact then LIKE matching.
  /// [filenameWithoutExt] should already be sanitized (no brackets/parens).
  /// Returns the game_id, or null if not found.
  static Future<int?> findGameIdByFilename(
    String systemFolderName,
    String filenameWithoutExt,
  ) async {
    final db = await SqliteService.getDatabase();

    const consoleSubquery = '''
      SELECT asys.ra_id
      FROM app_systems asys
      WHERE asys.folder_name = ?
    ''';

    // Exact title match
    final exactResults = await db.rawQuery(
      '''
      SELECT g.game_id
      FROM app_ra_game_list g
      WHERE g.console_id = ($consoleSubquery)
        AND g.title = ?
      ORDER BY g.title DESC
      LIMIT 1
      ''',
      [systemFolderName, filenameWithoutExt],
    );
    if (exactResults.isNotEmpty) {
      return int.tryParse(exactResults.first['game_id']?.toString() ?? '0') ??
          0;
    }

    // LIKE match with normalized search pattern
    final searchPattern =
        '%${filenameWithoutExt.replaceAll(' - ', ' ').replaceAll(':', '').replaceAll(' ', '%').trim()}%';
    final preferHackMatches = filenameWithoutExt.toLowerCase().contains('hack');

    final likeResults = await db.rawQuery(
      '''
      SELECT g.game_id
      FROM app_ra_game_list g
      WHERE g.console_id = ($consoleSubquery)
        AND g.title LIKE ? 
      ORDER BY
        CASE
          WHEN ? = 1 AND g.title LIKE '~Hack~%' THEN 0
          WHEN ? = 1 THEN 1
          WHEN ? = 0 AND g.title LIKE '~Hack~%' THEN 1
          ELSE 0
        END,
        CASE WHEN g.title LIKE '%[Subset%' THEN 1 ELSE 0 END,
        LENGTH(g.title) ASC,
        g.title ASC
      LIMIT 1
      ''',
      [
        systemFolderName,
        searchPattern,
        preferHackMatches ? 1 : 0,
        preferHackMatches ? 1 : 0,
        preferHackMatches ? 1 : 0,
      ],
    );
    if (likeResults.isNotEmpty) {
      return int.tryParse(likeResults.first['game_id']?.toString() ?? '0') ?? 0;
    }

    return null;
  }

  static Future<OwnedWeekGameResolution?> findBestLocalGameByRaGameId(
    int raGameId,
  ) async {
    final db = await SqliteService.getDatabase();
    final results = await db.rawQuery(
      '''
      SELECT
        ur.*,
        s.folder_name AS system_folder_name,
        s.real_name AS system_real_name,
        s.short_name AS system_short_name
      FROM user_roms ur
      JOIN app_systems s ON ur.app_system_id = s.id
      WHERE ur.id_ra = ?
      ORDER BY
        CASE WHEN ur.last_played IS NULL THEN 1 ELSE 0 END ASC,
        ur.last_played DESC,
        ur.is_favorite DESC,
        LOWER(COALESCE(ur.title_name, ur.filename)) ASC
      LIMIT 1
      ''',
      [raGameId],
    );
    if (results.isEmpty) return null;

    final game = DatabaseGameModel.fromJson(
      Map<String, dynamic>.from(results.first),
    );
    return OwnedWeekGameResolution(raGameId: raGameId, game: game);
  }
}
