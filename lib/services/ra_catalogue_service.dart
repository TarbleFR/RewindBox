import 'dart:convert';

import 'package:http/http.dart' as http;

import '../repositories/retro_achievements_repository.dart';
import 'logger_service.dart';
import 'retro_achievements_service.dart';

/// Normalized row returned by `API_GetGameList.php?f=1&h=1`.
class RaCatalogueEntry {
  const RaCatalogueEntry({
    required this.gameId,
    required this.title,
    required this.consoleId,
    required this.consoleName,
    required this.imageIcon,
    required this.numAchievements,
    required this.numLeaderboards,
    required this.points,
    this.dateModified,
    this.forumTopicId,
    required this.hashes,
  });

  final int gameId;
  final String title;
  final int consoleId;
  final String consoleName;
  final String imageIcon;
  final int numAchievements;
  final int numLeaderboards;
  final int points;
  final String? dateModified;
  final int? forumTopicId;
  final List<String> hashes;

  factory RaCatalogueEntry.fromJson(
    Map<String, dynamic> json,
    int fallbackConsoleId,
  ) {
    final rawHashes = json['Hashes'];
    final hashes = rawHashes is List
        ? rawHashes
              .map((h) => h.toString().trim().toLowerCase())
              .where((h) => h.length == 32)
              .toSet()
              .toList(growable: false)
        : const <String>[];
    return RaCatalogueEntry(
      gameId: (json['ID'] as num?)?.toInt() ?? 0,
      title: (json['Title'] ?? '').toString().trim(),
      consoleId: (json['ConsoleID'] as num?)?.toInt() ?? fallbackConsoleId,
      consoleName: (json['ConsoleName'] ?? '').toString().trim(),
      imageIcon: (json['ImageIcon'] ?? '').toString().trim(),
      numAchievements: (json['NumAchievements'] as num?)?.toInt() ?? 0,
      numLeaderboards: (json['NumLeaderboards'] as num?)?.toInt() ?? 0,
      points: (json['Points'] as num?)?.toInt() ?? 0,
      dateModified: json['DateModified']?.toString(),
      forumTopicId: (json['ForumTopicID'] as num?)?.toInt(),
      hashes: hashes,
    );
  }
}

/// Summary of one library console eligible for catalogue sync.
class RaLibraryConsoleSync {
  const RaLibraryConsoleSync({required this.consoleId, this.refreshedAt});
  final int consoleId;
  final DateTime? refreshedAt;
}

/// Downloads up-to-date RetroAchievements console catalogues (`API_GetGameList`)
/// using the player's own Web API key and atomically updates only that console
/// in `app_ra_game_list`. Failures always retain the existing local catalogue.
class RaCatalogueService {
  static const Duration staleAfter = Duration(days: 1);
  static const int pageSize = 500;
  static const int _maxOffset = 100000;

  RaCatalogueService({
    http.Client? client,
    Future<void> Function()? pace,
    Future<List<RaLibraryConsoleSync>> Function()? loadConsoles,
    Future<void> Function(
      int consoleId,
      List<RaCatalogueEntry> entries,
      DateTime refreshedAt,
    )?
    replaceConsole,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null,
       _pace =
           pace ??
           (() => Future<void>.delayed(const Duration(milliseconds: 300))),
       _loadConsoles =
           loadConsoles ?? RetroAchievementsRepository.getLibraryRaConsoles,
       _replaceConsole =
           replaceConsole ?? RetroAchievementsRepository.replaceRaCatalogue;

  final http.Client _client;
  final bool _ownsClient;
  final Future<void> Function() _pace;
  final Future<List<RaLibraryConsoleSync>> Function() _loadConsoles;
  final Future<void> Function(
    int consoleId,
    List<RaCatalogueEntry> entries,
    DateTime refreshedAt,
  )
  _replaceConsole;

  static final _log = LoggerService.instance;

  void close() {
    if (_ownsClient) _client.close();
  }

  /// Fetches every game with achievements and hashes for [consoleId].
  /// Never logs the URL or API key.
  Future<List<RaCatalogueEntry>> fetchConsole(
    int consoleId,
    String apiKey, {
    bool Function()? isCancelled,
  }) async {
    final trimmedKey = RetroAchievementsService.resolveApiKey(apiKey);
    if (trimmedKey.isEmpty) {
      throw StateError('A RetroAchievements API key is required');
    }
    final entries = <RaCatalogueEntry>[];
    final seenIds = <int>{};
    for (var offset = 0; ; offset += pageSize) {
      if (offset > 0) await _pace();
      if (isCancelled?.call() ?? false) {
        throw StateError('Catalogue sync cancelled');
      }
      final uri = Uri.https(
        'retroachievements.org',
        '/API/API_GetGameList.php',
        {
          'y': trimmedKey,
          'i': '$consoleId',
          'f': '1',
          'h': '1',
          'o': '$offset',
          'c': '$pageSize',
        },
      );
      final response = await _client
          .get(
            uri,
            headers: const {
              'User-Agent': 'NeoStation/1.0',
              'Accept': 'application/json',
            },
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        // Never log URI or response body: the URI carries the user's API key.
        throw StateError('Catalogue HTTP ${response.statusCode}');
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! List || decoded.length > pageSize) {
        throw const FormatException('Invalid catalogue page');
      }
      for (final raw in decoded) {
        if (raw is! Map) {
          throw const FormatException('Invalid catalogue entry');
        }
        final entry = RaCatalogueEntry.fromJson(
          Map<String, dynamic>.from(raw),
          consoleId,
        );
        if (entry.gameId <= 0) continue;
        if (!seenIds.add(entry.gameId)) {
          throw const FormatException('Duplicate catalogue game id');
        }
        if (entry.hashes.isNotEmpty) {
          entries.add(entry);
        }
      }
      if (decoded.length < pageSize) return entries;
      if (offset >= _maxOffset) {
        throw const FormatException('Catalogue offset limit exceeded');
      }
    }
  }

  /// Syncs every stale console present in the user's library (plus canonical
  /// sister consoles like NES/FDS, DS/DSi, PCE/PCE-CD). Returns the number of
  /// consoles successfully updated.
  Future<int> refresh({
    required String apiKey,
    bool force = false,
    DateTime? now,
    bool Function()? isCancelled,
    void Function(int done, int total, int consoleId)? onProgress,
    void Function(String error)? onFailure,
  }) async {
    final trimmedKey = RetroAchievementsService.resolveApiKey(apiKey);
    if (trimmedKey.isEmpty) return 0;
    final checkedAt = (now ?? DateTime.now()).toUtc();
    final baseConsoles = await _loadConsoles();

    final seen = <int>{};
    final refreshedByConsole = <int, DateTime?>{};
    for (final item in baseConsoles) {
      if (item.consoleId <= 0) continue;
      refreshedByConsole[item.consoleId] = item.refreshedAt;
      seen.add(item.consoleId);
      for (final sister in RetroAchievementsService.relatedConsoleIds(
        item.consoleId,
      )) {
        if (sister > 0 && seen.add(sister)) {
          refreshedByConsole.putIfAbsent(sister, () => null);
        }
      }
    }

    final pending = <int>[];
    for (final entry in refreshedByConsole.entries) {
      final last = entry.value;
      final isFresh =
          last != null &&
          !last.isAfter(checkedAt) &&
          checkedAt.difference(last) < staleAfter;
      if (force || !isFresh) pending.add(entry.key);
    }
    pending.sort();

    int updated = 0;
    for (var i = 0; i < pending.length; i++) {
      if (isCancelled?.call() ?? false) break;
      final consoleId = pending[i];
      onProgress?.call(i, pending.length, consoleId);
      try {
        final entries = await fetchConsole(
          consoleId,
          trimmedKey,
          isCancelled: isCancelled,
        );
        if (isCancelled?.call() ?? false) break;
        await _replaceConsole(consoleId, entries, checkedAt);
        updated++;
        if (i + 1 < pending.length) await _pace();
      } catch (e) {
        if (isCancelled?.call() ?? false) break;
        final reason = e is StateError ? e.message : e.runtimeType.toString();
        _log.w(
          'RA catalogue refresh stopped at console $consoleId ($reason); keeping local data',
        );
        onFailure?.call(reason);
        break;
      }
    }
    if (pending.isNotEmpty) {
      onProgress?.call(updated, pending.length, 0);
    }
    return updated;
  }
}
