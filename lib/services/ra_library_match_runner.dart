import 'package:flutter/foundation.dart';

import '../data/datasources/sqlite_service.dart';
import '../models/game_model.dart';
import 'logger_service.dart';
import 'ra_catalogue_service.dart';
import 'retro_achievements_helper.dart';
import 'retro_achievements_identity.dart';
import 'retroachievements_hash_service.dart';

/// Background library matcher that refreshes stale RA console catalogues and
/// computes/resolves hashes for unmatched ROMs with pause support.
class RaLibraryMatchRunner extends ChangeNotifier {
  RaLibraryMatchRunner({
    RaCatalogueService? catalogueService,
    Future<List<GameModel>> Function({required bool recheckUnknown})? loadRoms,
    Future<String?> Function(GameModel game)? hashGame,
    Future<RetroAchievementsIdentity?> Function(
      GameModel game,
      String? hash, {
      bool online,
      bool forceRefresh,
    })?
    identifyFile,
    Future<void> Function()? paceNetwork,
  }) : _catalogueService = catalogueService,
       _loadRoms = loadRoms ?? _defaultLoadRoms,
       _hashGame = hashGame ?? RetroAchievementsHashService.generateHashForGame,
       _identifyFile = identifyFile ?? RetroAchievementsHelper.fileIdentity,
       _paceNetwork =
           paceNetwork ??
           (() => Future<void>.delayed(const Duration(milliseconds: 250)));

  static final RaLibraryMatchRunner shared = RaLibraryMatchRunner();
  static final _log = LoggerService.instance;

  final RaCatalogueService? _catalogueService;
  final Future<List<GameModel>> Function({required bool recheckUnknown})
  _loadRoms;
  final Future<String?> Function(GameModel game) _hashGame;
  final Future<RetroAchievementsIdentity?> Function(
    GameModel game,
    String? hash, {
    bool online,
    bool forceRefresh,
  })
  _identifyFile;
  final Future<void> Function() _paceNetwork;

  bool _running = false;
  bool _pauseRequested = false;
  bool _syncingCatalogue = false;
  int _processed = 0;
  int _total = 0;
  int _matched = 0;
  int _unmatched = 0;
  String _currentGameName = '';
  DateTime? _lastCompletedAt;
  String? _lastError;

  bool get running => _running;
  bool get pauseRequested => _pauseRequested;
  bool get syncingCatalogue => _syncingCatalogue;
  int get processed => _processed;
  int get total => _total;
  int get matched => _matched;
  int get unmatched => _unmatched;
  String get currentGameName => _currentGameName;
  DateTime? get lastCompletedAt => _lastCompletedAt;
  String? get lastError => _lastError;

  static Future<List<GameModel>> _defaultLoadRoms({
    required bool recheckUnknown,
  }) async {
    final db = await SqliteService.getDatabase();
    final whereExtra = recheckUnknown
        ? ''
        : 'AND (ur.id_ra IS NULL OR ur.id_ra <= 0)';
    final rows = await db.rawQuery('''
      SELECT
        ur.rom_path,
        ur.filename,
        ur.title_name,
        ur.ra_hash,
        ur.id_ra,
        s.folder_name AS system_folder_name
      FROM user_roms ur
      JOIN app_systems s ON ur.app_system_id = s.id
      WHERE s.ra_id IS NOT NULL AND s.ra_id > 0
        AND ur.rom_path IS NOT NULL AND ur.rom_path != ''
        $whereExtra
      ORDER BY s.folder_name ASC, ur.filename ASC
    ''');
    return rows
        .map((row) {
          final romPath = row['rom_path']?.toString() ?? '';
          final filename = row['filename']?.toString() ?? '';
          final title = row['title_name']?.toString().trim();
          final systemFolder = row['system_folder_name']?.toString();
          final raHash = row['ra_hash']?.toString();
          return GameModel(
            romname: filename,
            realname: title != null && title.isNotEmpty ? title : filename,
            name: title != null && title.isNotEmpty ? title : filename,
            year: '',
            developer: '',
            publisher: '',
            genre: '',
            players: '',
            rating: 0,
            systemFolderName: systemFolder,
            romPath: romPath,
            raHash: (raHash != null && raHash.isNotEmpty) ? raHash : null,
          );
        })
        .where((g) => g.romPath != null && g.romPath!.isNotEmpty)
        .toList(growable: false);
  }

  /// Requests a cooperative pause after the current ROM finishes.
  void pause() {
    if (!_running) return;
    _pauseRequested = true;
    notifyListeners();
  }

  /// Runs catalogue refresh (when [apiKey] is available) followed by ROM
  /// hashing and identification for all eligible library games.
  Future<void> start({
    String? apiKey,
    bool forceCatalogueRefresh = false,
    bool recheckUnknown = false,
  }) async {
    if (_running) return;
    _running = true;
    _pauseRequested = false;
    _syncingCatalogue = false;
    _processed = 0;
    _total = 0;
    _matched = 0;
    _unmatched = 0;
    _currentGameName = '';
    _lastError = null;
    notifyListeners();

    RaCatalogueService? ownedCatalogue;
    try {
      final trimmedKey = apiKey?.trim() ?? '';
      if (trimmedKey.isNotEmpty) {
        _syncingCatalogue = true;
        notifyListeners();
        final catalogue =
            _catalogueService ?? (ownedCatalogue = RaCatalogueService());
        await catalogue.refresh(
          apiKey: trimmedKey,
          force: forceCatalogueRefresh,
          isCancelled: () => _pauseRequested,
          onFailure: (err) => _lastError = err,
        );
        _syncingCatalogue = false;
        notifyListeners();
      }
      if (_pauseRequested) return;

      final games = await _loadRoms(recheckUnknown: recheckUnknown);
      _total = games.length;
      notifyListeners();

      final store = RetroAchievementsHashService.identityStore;
      for (final game in games) {
        if (_pauseRequested) break;
        _currentGameName = game.name;
        notifyListeners();

        final hash = await _hashGame(game);
        bool willQueryOnline = false;
        if (hash != null && hash.isNotEmpty) {
          try {
            final cached = await store.cachedLookup(
              hash.toLowerCase(),
              DateTime.now(),
            );
            willQueryOnline = cached == null || (recheckUnknown && cached == 0);
          } catch (_) {
            willQueryOnline = true;
          }
        }
        final identity = await _identifyFile(
          game,
          hash,
          online: true,
          forceRefresh: recheckUnknown,
        );
        if (identity?.gameId != null && identity!.gameId! > 0) {
          _matched++;
        } else {
          _unmatched++;
        }
        _processed++;
        notifyListeners();
        if (willQueryOnline && !_pauseRequested) {
          await _paceNetwork();
        }
      }
      if (!_pauseRequested) {
        _lastCompletedAt = DateTime.now();
      }
    } catch (e) {
      _lastError = e.runtimeType.toString();
      _log.w('RA library matcher stopped: $_lastError');
    } finally {
      ownedCatalogue?.close();
      _syncingCatalogue = false;
      _running = false;
      _currentGameName = '';
      notifyListeners();
    }
  }
}
