import 'dart:io';

import '../services/melonx_internal_service.dart';
import '../services/melonx_retired_library_cleanup.dart';

import 'package:neostation/services/logger_service.dart';

import '../models/database_game_model.dart';
import '../data/datasources/sqlite_database_service.dart';
import '../data/datasources/sqlite_service.dart';
import '../providers/file_provider.dart';
import '../services/game_file_deletion.dart';
import '../services/hinoki_internal_service.dart';
import '../services/rpcs3_internal_service.dart';
import '../services/rpcs3_library_file_deletion.dart';
import '../services/rpcs3_library_service.dart';
import '../services/s2arm_internal_service.dart';

/// Repository for game data access operations.
class GameRepository {
  static Future<void> _retireExternalSwitch() async {
    if (Platform.isIOS) await MelonxRetiredLibraryCleanup.run();
  }

  /// Returns all games grouped by system folder name.
  static Future<Map<String, List<DatabaseGameModel>>> loadDatabase() async {
    await _retireExternalSwitch();
    return SqliteDatabaseService.loadDatabase();
  }

  /// Returns all games registered for [systemFolderName].
  static Future<List<DatabaseGameModel>> loadGamesForSystem(
    String systemFolderName,
  ) async {
    if (Platform.isIOS && systemFolderName.toLowerCase() == 'switch') {
      await MelonxRetiredLibraryCleanup.run();
    }
    return SqliteDatabaseService.loadGamesForSystem(systemFolderName);
  }

  /// Toggles favorite status for a game.
  static Future<void> toggleFavorite(
    String systemFolderName,
    String filename,
  ) => SqliteDatabaseService.toggleFavorite(systemFolderName, filename);

  /// Records that a game was played (updates timestamp and play stats).
  static Future<void> recordGamePlayed(
    String systemFolderName,
    String filename,
  ) => SqliteDatabaseService.recordGamePlayed(systemFolderName, filename);

  /// Persists updated metadata for a game.
  static Future<void> updateGame(
    String systemFolderName,
    DatabaseGameModel updatedGame,
  ) => SqliteDatabaseService.updateGame(systemFolderName, updatedGame);

  /// Returns global stats: totalSystems, totalRoms, favoriteRoms, playedRoms.
  static Future<Map<String, dynamic>> getStats() async {
    await _retireExternalSwitch();
    return SqliteDatabaseService.getStats();
  }

  /// Returns ROM counts keyed by system folder name.
  static Future<Map<String, int>> getRomCounts() async {
    await _retireExternalSwitch();
    return SqliteDatabaseService.getRomCounts();
  }

  /// Removes all ROM entries associated with a specific folder path.
  static Future<int> deleteRomsByFolderPath(String folderPath) =>
      SqliteService.deleteRomsByFolderPath(folderPath);

  /// Permanently deletes a game, its database metadata, and all associated
  /// scraped media files (screenshots, fanart, wheel, boxart, video) from disk.
  static Future<void> deleteGame({
    String? appSystemId,
    required String filename,
    required String systemFolderName,
    required String romBaseName,
    String? romPath,
    FileProvider? fileProvider,
    bool deleteScrapedMedia = true,
  }) async {
    if (Platform.isIOS && systemFolderName.toLowerCase() == 'switch') {
      final extension = romPath?.split('.').last.toLowerCase();
      if (!MelonxInternalService.isRetiredLink(romPath ?? '') &&
          !MelonxInternalService.gameExtensions.contains(extension)) {
        throw StateError('localGameRequired');
      }
      return MelonxInternalService.editLibrary(
        () => _deleteGame(
          appSystemId: appSystemId,
          filename: filename,
          systemFolderName: systemFolderName,
          romBaseName: romBaseName,
          romPath: romPath,
          fileProvider: fileProvider,
          deleteScrapedMedia: deleteScrapedMedia,
        ),
      );
    }
    return _deleteGame(
      appSystemId: appSystemId,
      filename: filename,
      systemFolderName: systemFolderName,
      romBaseName: romBaseName,
      romPath: romPath,
      fileProvider: fileProvider,
      deleteScrapedMedia: deleteScrapedMedia,
    );
  }

  static Future<void> _deleteGame({
    String? appSystemId,
    required String filename,
    required String systemFolderName,
    required String romBaseName,
    String? romPath,
    FileProvider? fileProvider,
    bool deleteScrapedMedia = true,
  }) async {
    final log = LoggerService.instance;

    final operation = DateTime.now().microsecondsSinceEpoch;
    log.i(
      'GameDelete[$operation] begin system=$systemFolderName file=$filename',
    );
    if (appSystemId == null) {
      throw StateError('Cannot delete a game without its system ID.');
    }
    if (romPath == null || romPath.isEmpty) {
      throw StateError('Cannot delete a game without its source path.');
    }
    var canRemoveSharedMedia = true;
    try {
      if (systemFolderName.toLowerCase() == 'switch' &&
          MelonxInternalService.isRetiredLink(romPath)) {
        // Retired external links identify only a library row. Never derive a
        // filesystem target from their title ID, authority or query parameters.
        canRemoveSharedMedia = await SqliteService.deleteGame(
          appSystemId,
          filename,
          romPath: romPath,
        );
        log.i('GameDelete[$operation] retired_switch_reference_removed');
      } else if (Rpcs3LibraryService.isVirtualLibraryPath(romPath)) {
        final titleId = Uri.parse(romPath).queryParameters['title-id'];
        if (systemFolderName.toLowerCase() != 'ps3' || titleId == null) {
          throw StateError('Invalid RPCS3 library entry.');
        }
        await Rpcs3InternalService.deleteInstalledGame(titleId);
      } else if (Platform.isIOS && systemFolderName.toLowerCase() == 'ps3') {
        // Build 557: a disc image of the library folder (roms/ps3), with
        // RPCS3's copy when it was installed. Before, a row without a title
        // ID could not be deleted ("Invalid RPCS3 library entry.") and a
        // linked row lost only RPCS3's copy: the next scan listed it again.
        canRemoveSharedMedia = await Rpcs3LibraryFileDeletion.deleteGame(
          appSystemId: appSystemId,
          filename: filename,
          romPath: romPath,
        );
        log.i('GameDelete[$operation] rpcs3_library_file_complete');
      } else if (systemFolderName.toLowerCase() == 'switch2') {
        // The export folder (only inside RewindBox's S2Arm/Games) and the
        // prepared data, saves kept; a linked export elsewhere loses its row only.
        final deletedExport = await S2ArmInternalService.deleteGame(romPath);
        log.i('GameDelete[$operation] s2arm_complete export=$deletedExport');
        canRemoveSharedMedia = await SqliteService.deleteGame(
          appSystemId,
          filename,
          romPath: romPath,
        );
      } else if (Platform.isIOS && systemFolderName.toLowerCase() == 'vita') {
        // Remove the `.psvita` stub and Hinoki's installed `ux0/app/<titleId>`
        // (plus license/patch/addcont and per-title caches), keeping saves.
        await HinokiInternalService.deleteGame(romPath);
        log.i('GameDelete[$operation] hinoki_complete');
        canRemoveSharedMedia = await SqliteService.deleteGame(
          appSystemId,
          filename,
          romPath: romPath,
        );
      } else {
        await GameFileDeletion.delete(romPath);
        log.i('GameDelete[$operation] filesystem_complete');
        canRemoveSharedMedia = await SqliteService.deleteGame(
          appSystemId,
          filename,
          romPath: romPath,
        );
      }
      log.i('GameDelete[$operation] database_complete');
    } catch (error, stack) {
      log.e(
        'GameDelete[$operation] failed; deletion not acknowledged',
        error: error,
        stackTrace: stack,
      );
      rethrow;
    }

    if (!deleteScrapedMedia || !canRemoveSharedMedia) return;
    final deletedMedia = await deleteNeoStationScrapedMedia(
      systemFolderName: systemFolderName,
      filename: filename,
      romBaseName: romBaseName,
      fileProvider: fileProvider,
    );

    if (deletedMedia > 0) {
      log.i(
        'deleteGame: Deleted $deletedMedia scraped media files for $filename',
      );
    }
  }

  /// Deletes scraped media files owned by NeoStation under the configured
  /// [media/] directory. ES-DE [downloaded_media/] files are never touched.
  ///
  /// Returns the number of files deleted. Media is matched by the ROM base
  /// name (with and without extension) and the original filename so playlists
  /// created by the multi-disc organizer are handled correctly.
  static Future<int> deleteNeoStationScrapedMedia({
    required String systemFolderName,
    required String filename,
    required String romBaseName,
    FileProvider? fileProvider,
    String? mediaDirectoryPath,
  }) async {
    final log = LoggerService.instance;
    final mediaDir =
        mediaDirectoryPath ?? fileProvider?.getMediaDirectoryPath();
    if (mediaDir == null) {
      log.w('deleteNeoStationScrapedMedia: mediaDir is null, skipping');
      return 0;
    }

    // Media files are stored using the ROM name WITHOUT extension
    final strippedBase = _stripExtension(romBaseName);
    final strippedFilename = _stripExtension(filename);

    const mediaTypes = [
      'screenshots',
      'fanarts',
      'wheels',
      'box2d',
      'videos',
      'manuals',
      // Faces of the 3D box and its editions manifest (docs/game-box-3d.md).
      'box2dback',
      'box2dside',
      'support2d',
      'box2dfull',
      'boxmeta',
    ];
    const extensions = ['png', 'jpg', 'jpeg', 'webp', 'mp4', 'pdf', 'json'];
    int deletedMedia = 0;

    for (final type in mediaTypes) {
      final folder = Directory('$mediaDir/$systemFolderName/$type');
      try {
        if (!await folder.exists()) continue;
        final files = await folder.list().toList();
        for (final entity in files) {
          if (entity is File) {
            final name = entity.uri.pathSegments.last;
            final base = name.contains('.')
                ? name.substring(0, name.lastIndexOf('.'))
                : name;
            if (base == strippedBase ||
                base == strippedFilename ||
                base == romBaseName ||
                base == filename) {
              final ext = name.contains('.')
                  ? name.substring(name.lastIndexOf('.') + 1).toLowerCase()
                  : '';
              if (extensions.contains(ext)) {
                await entity.delete();
                deletedMedia++;
              }
            }
          }
        }
      } catch (e) {
        log.e(
          'deleteNeoStationScrapedMedia: Error deleting $type media for $filename: $e',
        );
      }
    }

    // Back scans of other editions: one folder per game.
    for (final base in {strippedBase, strippedFilename}) {
      if (base.isEmpty) continue;
      final editions = Directory(
        '$mediaDir/$systemFolderName/box2dback-editions/$base',
      );
      try {
        if (await editions.exists()) {
          final count = (await editions.list().toList())
              .whereType<File>()
              .length;
          await editions.delete(recursive: true);
          deletedMedia += count;
        }
      } catch (e) {
        log.e(
          'deleteNeoStationScrapedMedia: Error deleting box editions for $filename: $e',
        );
      }
    }

    if (deletedMedia > 0) {
      FileProvider.invalidateAllMediaCaches();
    }

    return deletedMedia;
  }

  // ── Single ROM operations ─────────────────────────────────────────────────

  static Future<DatabaseGameModel?> getSingleGame(
    String systemId,
    String filename,
  ) async {
    await _retireExternalSwitch();
    return SqliteService.getSingleGame(systemId, filename);
  }

  static Future<List<DatabaseGameModel>> getAllGames() async {
    await _retireExternalSwitch();
    return SqliteService.getAllGames();
  }

  static Future<List<DatabaseGameModel>> getFavoriteGames() async {
    await _retireExternalSwitch();
    return SqliteService.getFavoriteGames();
  }

  static Future<List<DatabaseGameModel>> getGamesBySystem(String systemId) async {
    await _retireExternalSwitch();
    return SqliteService.getGamesBySystem(systemId);
  }

  static Future<void> updatePlayTime(String romPath, int seconds) =>
      SqliteService.updatePlayTime(romPath, seconds);

  static Future<void> toggleRomFavoriteByPath(String romPath) =>
      SqliteService.toggleRomFavorite(romPath);

  static Future<void> recordRomPlayedByPath(String romPath) =>
      SqliteService.recordRomPlayed(romPath);

  // ── Sync-related ROM lookups ───────────────────────────────────────────────

  /// Returns the system folder_name for a game by exact romname, or null.
  static Future<String?> getSystemFolderForGame(String romname) async {
    final db = await SqliteService.getDatabase();
    final result = await db.rawQuery(
      '''
      SELECT s.folder_name
      FROM user_roms ur
      JOIN app_systems s ON ur.app_system_id = s.id
      WHERE ur.filename = ?
      LIMIT 1
      ''',
      [romname],
    );
    return result.isNotEmpty ? result.first['folder_name']?.toString() : null;
  }

  /// Returns the raw app_system_id for a game by exact romname, or null.
  static Future<String?> getSystemIdForGame(String romname) async {
    final db = await SqliteService.getDatabase();
    final result = await db.query(
      'user_roms',
      columns: ['app_system_id'],
      where: 'filename = ?',
      whereArgs: [romname],
      limit: 1,
    );
    return result.isNotEmpty ? result.first['app_system_id']?.toString() : null;
  }

  /// Finds a Switch ROM matching [nameQuery] by title_name or filename prefix.
  /// Returns {filename, title_name, title_id, rom_path} or null.
  static Future<Map<String, dynamic>?> findSwitchGameByName(
    String nameQuery,
  ) async {
    final db = await SqliteService.getDatabase();
    final result = await db.rawQuery(
      '''
      SELECT filename, title_name, title_id, rom_path
      FROM user_roms
      WHERE (title_name LIKE ? OR filename LIKE ?)
        AND app_system_id = 'switch'
      LIMIT 1
      ''',
      ['%$nameQuery%', '$nameQuery%'],
    );
    return result.isNotEmpty ? Map<String, dynamic>.from(result.first) : null;
  }

  /// Finds a ROM by filename prefix and returns {filename, title_name, folder_name} or null.
  static Future<Map<String, dynamic>?> findRomByFilenamePrefix(
    String prefix,
  ) async {
    final db = await SqliteService.getDatabase();
    final result = await db.rawQuery(
      '''
      SELECT ur.filename, ur.title_name, s.folder_name, ur.app_emulator_unique_id AS emulator_name
      FROM user_roms ur
      JOIN app_systems s ON ur.app_system_id = s.id
      WHERE ur.filename LIKE ?
      LIMIT 1
      ''',
      ['$prefix%'],
    );
    return result.isNotEmpty ? Map<String, dynamic>.from(result.first) : null;
  }

  /// Finds a Switch ROM by [titleId]. Returns {filename, title_name} or null.
  static Future<Map<String, dynamic>?> findSwitchGameByTitleId(
    String titleId,
  ) async {
    final db = await SqliteService.getDatabase();
    final result = await db.rawQuery(
      '''
      SELECT ur.filename, ur.title_name
      FROM user_roms ur
      JOIN app_systems s ON ur.app_system_id = s.id
      WHERE UPPER(ur.title_id) = UPPER(?) AND s.folder_name = ?
      LIMIT 1
      ''',
      [titleId, 'switch'],
    );
    return result.isNotEmpty ? Map<String, dynamic>.from(result.first) : null;
  }

  /// Returns the title_id for a game using flexible filename/title matching, or null.
  static Future<String?> getTitleIdForGame(
    String romname,
    String gameName,
  ) async {
    final db = await SqliteService.getDatabase();
    final result = await db.rawQuery(
      'SELECT title_id FROM user_roms WHERE filename = ? OR filename LIKE ? OR title_name LIKE ? LIMIT 1',
      [romname, '$romname.%', '%$gameName%'],
    );
    if (result.isNotEmpty && result.first['title_id'] != null) {
      return result.first['title_id'].toString();
    }
    return null;
  }

  /// Persists a [titleId] for the ROM identified by [romname].
  static Future<void> updateGameTitleId(String romname, String titleId) async {
    final db = await SqliteService.getDatabase();
    await db.rawUpdate('UPDATE user_roms SET title_id = ? WHERE filename = ?', [
      titleId,
      romname,
    ]);
  }

  /// Resets play time and last played timestamp for a ROM.
  static Future<void> resetPlayTime(String systemFolderName, String romname) =>
      SqliteService.resetRomPlayTime(systemFolderName, romname);

  /// Sets per-ROM emulator override.
  static Future<void> setEmulatorOverride(
    String systemFolderName,
    String romname,
    String? emulatorUniqueId,
    int? emulatorOsId,
  ) => SqliteService.setRomEmulatorOverride(
    systemFolderName,
    romname,
    emulatorUniqueId,
    emulatorOsId,
  );

  /// Returns the localized description for a ROM.
  static Future<String> getLocalizedDescription(
    String romname,
    String systemId,
  ) => SqliteService.getLocalizedGameDescription(romname, systemId);

  /// Updates the box2d aspect ratio for a specific game.
  static Future<void> updateBox2dAspectRatio(
    String systemId,
    String filename,
    String ratio,
  ) => SqliteService.updateBox2dAspectRatio(systemId, filename, ratio);

  /// Strips the last file extension from a filename.
  static String _stripExtension(String name) {
    final dot = name.lastIndexOf('.');
    return dot == -1 ? name : name.substring(0, dot);
  }
}
