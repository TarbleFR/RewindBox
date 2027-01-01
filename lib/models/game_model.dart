import 'dart:io';

import 'package:path/path.dart' as path;

import '../providers/file_provider.dart';
import '../services/switch2_export_content.dart';
import 'database_game_model.dart';

/// Represents a unified game entity combining metadata, filesystem info, and database state.
///
/// This model is the primary data structure used within the UI to display game
/// details, manage favorites, and handle asset loading (screenshots, videos).
class GameModel {
  /// The raw filename of the game ROM (including extension).
  final String romname;

  /// The sanitized, human-readable name of the game (e.g., from metadata).
  final String realname;

  /// The title used for UI display (may differ from [realname] or [romname]).
  final String name;

  /// Collection of game descriptions translated into multiple languages.
  final Map<String, String?>? descriptions;

  /// Release year or full date string.
  final String year;

  /// Studio or individual responsible for developing the game.
  final String developer;

  /// Company responsible for publishing the game.
  final String publisher;

  /// Genre classification (e.g., 'Platformer', 'RPG').
  final String genre;

  /// Supported player count (e.g., '1-2 Players').
  final String players;

  /// Game rating (typically on a 0.0 to 5.0 scale).
  final double rating;

  /// Whether the user has marked this game as a favorite.
  final bool? isFavorite;

  /// Timestamp of the last time the game was launched.
  final DateTime? lastPlayed;

  /// Total accumulated playtime in seconds.
  final int? playTime;

  /// Full absolute path to the game ROM file.
  final String? romPath;

  /// Name of the emulator used to launch this game.
  final String? emulatorName;

  /// Absolute path to the emulator executable.
  final String? emulatorPath;

  /// Libretro core identifier (for use with RetroArch).
  final String? coreName;

  /// Computed RetroAchievements hash used for game identification.
  final String? raHash;

  /// Platform-specific Title ID (e.g., for Switch or PS Vita).
  final String? titleId;

  /// Internal Title Name extracted from the ROM header.
  final String? titleName;

  /// Internal system identifier (e.g., 'nes', 'psx').
  final String? systemId;

  /// System folder name on the filesystem.
  final String? systemFolderName;

  /// Full descriptive name of the system (e.g., 'Nintendo Entertainment System').
  final String? systemRealName;

  /// Abbreviated name of the system (e.g., 'NES').
  final String? systemShortName;

  /// Box2D image aspect ratio (width/height) for grid display.
  final String? box2dAspectRatio;

  /// UI hint: Whether to display the [romname] as a subtitle in the details view.
  final bool showRomFileNameSubtitle;

  const GameModel({
    required this.romname,
    required this.realname,
    required this.name,
    this.descriptions,
    required this.year,
    required this.developer,
    required this.publisher,
    required this.genre,
    required this.players,
    required this.rating,
    this.isFavorite,
    this.lastPlayed,
    this.playTime,
    this.romPath,
    this.emulatorName,
    this.emulatorPath,
    this.coreName,
    this.raHash,
    this.systemId,
    this.systemFolderName,
    this.systemRealName,
    this.systemShortName,
    this.titleId,
    this.titleName,
    this.box2dAspectRatio,
    this.showRomFileNameSubtitle = false,
  });

  /// Creates a [GameModel] from a JSON metadata map.
  factory GameModel.fromJson(Map<String, dynamic> json) {
    return GameModel(
      romname: (json['romname'] ?? '').toString(),
      realname: (json['realname'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      descriptions: json['descriptions'] != null
          ? Map<String, String?>.from(
              (json['descriptions'] as Map).map(
                (key, value) => MapEntry(key.toString(), value?.toString()),
              ),
            )
          : (json['description'] != null &&
                    json['description'].toString().isNotEmpty
                ? {'en': json['description'].toString()}
                : null),
      year: (json['year'] ?? '').toString(),
      developer: (json['developer'] ?? '').toString(),
      publisher: (json['publisher'] ?? '').toString(),
      genre: (json['genre'] ?? '').toString(),
      players: (json['players'] ?? '').toString(),
      rating: json['rating'] != null
          ? double.tryParse(json['rating'].toString()) ?? 0.0
          : 0.0,
      showRomFileNameSubtitle:
          json['show_rom_filename_subtitle'] == true ||
          json['show_rom_filename_subtitle']?.toString() == '1',
    );
  }

  /// Transforms a [DatabaseGameModel] into a [GameModel].
  static bool isMeaningfulRpcs3MetadataNameForTesting(
    String? value, {
    required String? titleId,
    required String filename,
  }) {
    final name = value?.trim() ?? '';
    if (name.isEmpty) return false;

    String normalize(String candidate) =>
        candidate.trim().replaceAll(RegExp(r'\s+'), ' ').toUpperCase();

    final normalized = normalize(name);
    final syntheticNames = <String>{
      if (titleId != null && titleId.trim().isNotEmpty) normalize(titleId),
      normalize(filename),
      normalize(FileProvider.stripRomExtension(filename)),
    };
    return !syntheticNames.contains(normalized);
  }

  /// Resolves names from an existing database row, including rows created by
  /// older RPCS3 builds whose ScreenScraper value was only the Title ID.
  static ({String displayName, String realName, bool hasMeaningfulScrapedName})
  resolveDatabaseNamesForDisplay(DatabaseGameModel db) {
    final isRpcs3Virtual = db.romPath.toLowerCase().startsWith(
      'rpcs3-library://',
    );
    if (!isRpcs3Virtual) {
      final isSwitch2 =
          db.appSystemId == 'switch2' ||
          db.systemFolderName?.toLowerCase() == 'switch2';
      if (isSwitch2) {
        final scraped = db.screenscraperRealName?.trim();
        if (scraped != null &&
            scraped.isNotEmpty &&
            !Switch2ExportContent.isGenericTitle(scraped)) {
          return (
            displayName: scraped,
            realName: scraped,
            hasMeaningfulScrapedName: true,
          );
        }
      }
      final name = db.titleName ?? db.realName ?? db.filename;
      return (
        displayName: name,
        realName: db.realName ?? db.filename,
        hasMeaningfulScrapedName:
            db.screenscraperRealName?.trim().isNotEmpty ?? false,
      );
    }

    final scraped = db.screenscraperRealName?.trim();
    final realName = db.realName?.trim();
    final localTitle = db.titleName?.trim();
    final meaningfulScraped = isMeaningfulRpcs3MetadataNameForTesting(
      scraped,
      titleId: db.titleId,
      filename: db.filename,
    );
    final meaningfulReal = isMeaningfulRpcs3MetadataNameForTesting(
      realName,
      titleId: db.titleId,
      filename: db.filename,
    );
    final resolved =
        (meaningfulScraped ? scraped : null) ??
        (meaningfulReal ? realName : null) ??
        ((localTitle?.isNotEmpty ?? false) ? localTitle : null) ??
        db.filename;
    final resolvedReal =
        (meaningfulReal ? realName : null) ??
        ((localTitle?.isNotEmpty ?? false) ? localTitle : null) ??
        db.filename;
    return (
      displayName: resolved,
      realName: resolvedReal,
      hasMeaningfulScrapedName: meaningfulScraped,
    );
  }

  factory GameModel.fromDatabaseModel(DatabaseGameModel db) {
    final resolvedNames = resolveDatabaseNamesForDisplay(db);

    return GameModel(
      romname: db.romname,
      realname: resolvedNames.realName,
      name: resolvedNames.displayName,
      descriptions: db.descriptions,
      year: db.year ?? '',
      developer: db.developer ?? '',
      publisher: db.publisher ?? '',
      genre: db.genre ?? '',
      players: db.players ?? '',
      rating: db.rating ?? 0.0,
      isFavorite: db.isFavorite,
      lastPlayed: db.lastPlayed,
      playTime: db.playTime,
      romPath: db.romPath,
      emulatorName: db.emulatorName,
      emulatorPath: db.emulatorPath,
      coreName: db.coreName,
      raHash: db.raHash,
      systemId: db.appSystemId,
      systemFolderName: db.systemFolderName,
      systemRealName: db.systemRealName,
      systemShortName: db.systemShortName,
      titleId: db.titleId,
      titleName: db.titleName,
      box2dAspectRatio: db.box2dAspectRatio,
      showRomFileNameSubtitle: false,
    );
  }

  /// Converts the model instance into a JSON-compatible map.
  Map<String, dynamic> toJson() {
    return {
      'romname': romname,
      'realname': realname,
      'name': name,
      'description': getDescriptionForLanguage('en'),
      'descriptions': descriptions,
      'year': year,
      'developer': developer,
      'publisher': publisher,
      'genre': genre,
      'players': players,
      'rating': rating,
    };
  }

  /// Returns a new instance with the specified properties updated.
  GameModel copyWith({
    String? romname,
    String? realname,
    String? name,
    Map<String, String?>? descriptions,
    String? year,
    String? developer,
    String? publisher,
    String? genre,
    String? players,
    double? rating,
    bool? isFavorite,
    DateTime? lastPlayed,
    int? playTime,
    String? romPath,
    String? emulatorName,
    String? emulatorPath,
    String? coreName,
    String? raHash,
    String? systemId,
    String? systemFolderName,
    String? systemRealName,
    String? systemShortName,
    String? titleId,
    String? titleName,
    String? box2dAspectRatio,
    bool? showRomFileNameSubtitle,
  }) {
    return GameModel(
      romname: romname ?? this.romname,
      realname: realname ?? this.realname,
      name: name ?? this.name,
      descriptions: descriptions ?? this.descriptions,
      year: year ?? this.year,
      developer: developer ?? this.developer,
      publisher: publisher ?? this.publisher,
      genre: genre ?? this.genre,
      players: players ?? this.players,
      rating: rating ?? this.rating,
      isFavorite: isFavorite ?? this.isFavorite,
      lastPlayed: lastPlayed ?? this.lastPlayed,
      playTime: playTime ?? this.playTime,
      romPath: romPath ?? this.romPath,
      emulatorName: emulatorName ?? this.emulatorName,
      emulatorPath: emulatorPath ?? this.emulatorPath,
      coreName: coreName ?? this.coreName,
      raHash: raHash ?? this.raHash,
      systemId: systemId ?? this.systemId,
      systemFolderName: systemFolderName ?? this.systemFolderName,
      systemRealName: systemRealName ?? this.systemRealName,
      systemShortName: systemShortName ?? this.systemShortName,
      titleId: titleId ?? this.titleId,
      titleName: titleName ?? this.titleName,
      box2dAspectRatio: box2dAspectRatio ?? this.box2dAspectRatio,
      showRomFileNameSubtitle:
          showRomFileNameSubtitle ?? this.showRomFileNameSubtitle,
    );
  }

  /// Resolves the absolute path to the game's screenshot.
  String getScreenshotPath(
    String systemFolderName, [
    FileProvider? fileProvider,
  ]) {
    return getImagePath(systemFolderName, 'screenshots', fileProvider);
  }

  /// Returns the media lookup keys for this game, in priority order.
  ///
  /// MeloNX library rows are virtual: their launch path is a URL and their
  /// stable artwork key is the Nintendo Switch Title ID. ScreenScraper writes
  /// files such as `01006a800016e000.jpg`, while older NeoStation resolvers
  /// derived the lookup only from [romname]. Resolve the Title ID explicitly
  /// so virtual MeloNX artwork is found regardless of the synthetic filename
  /// (`*.melonx`) used by the database.
  List<String> _mediaLookupNames() {
    final names = <String>[];
    final normalizedRomPath = romPath?.toLowerCase() ?? '';
    final isMeloNxVirtual =
        normalizedRomPath.startsWith('melonx://') ||
        romname.toLowerCase().endsWith('.melonx');
    final isRpcs3Virtual =
        normalizedRomPath.startsWith('rpcs3-library://') ||
        romname.toLowerCase().endsWith('.rpcs3');

    final id = titleId?.trim();
    if ((isMeloNxVirtual || isRpcs3Virtual) && id != null && id.isNotEmpty) {
      names.add(id);
    }

    if (!names.contains(romname)) names.add(romname);
    return names;
  }

  /// Resolves the absolute path for a specific media type (e.g., 'screenshots', 'boxart').
  ///
  /// Attempts to find `.png`, `.jpg`, then `.jpeg`. For MeloNX virtual games
  /// the Nintendo Switch Title ID is tried before the synthetic ROM filename,
  /// matching the filenames written by ScreenScraper.
  String getImagePath(
    String systemFolderName,
    String imageType, [
    FileProvider? fileProvider,
  ]) {
    final lookupNames = _mediaLookupNames();
    final imageExtensions =
        (systemFolderName == 'switch2' || systemFolderName == 'vita')
        ? const ['png', 'jpg', 'jpeg', 'webp']
        : const ['png', 'jpg', 'jpeg'];

    if (fileProvider != null && fileProvider.isInitialized) {
      final cacheKey =
          'img|$systemFolderName|$imageType|$romname|${titleId ?? ''}|${romPath ?? ''}';
      return fileProvider.resolveCachedMedia(cacheKey, () {
        for (final mediaName in lookupNames) {
          for (final extension in imageExtensions) {
            final candidate = fileProvider.getMediaPath(
              systemFolderName,
              imageType,
              mediaName,
              extension,
            );
            if (File(candidate).existsSync()) {
              return (path: candidate, exists: true);
            }
          }

          // Fallback for filenames that must be used literally rather than
          // extension-stripped by FileProvider.
          for (final extension in imageExtensions) {
            final literalCandidate = path.join(
              fileProvider.getMediaDirectoryPath(),
              systemFolderName,
              imageType,
              '$mediaName.$extension',
            );
            if (File(literalCandidate).existsSync()) {
              return (path: literalCandidate, exists: true);
            }
          }
        }

        // ES-DE read-time fallback remains based on the real ROM filename.
        for (final candidate in fileProvider.getEsdeMediaCandidates(
          systemFolderName,
          imageType,
          romname,
        )) {
          if (File(candidate).existsSync()) {
            return (path: candidate, exists: true);
          }
        }

        // Return the canonical expected path even when no file exists yet. For
        // MeloNX this is Title-ID based, which also makes scrape cache eviction
        // target the exact path ScreenScraper writes.
        return (
          path: fileProvider.getMediaPath(
            systemFolderName,
            imageType,
            lookupNames.first,
            'png',
          ),
          exists: false,
        );
      }).path;
    }

    // Manual filesystem lookup logic.
    for (final mediaName in lookupNames) {
      final baseName = _stripRomExtension(mediaName);
      for (final extension in imageExtensions) {
        final candidate = path.join(
          'media',
          systemFolderName,
          imageType,
          '$baseName.$extension',
        );
        if (File(candidate).existsSync()) return candidate;
      }

      for (final extension in imageExtensions) {
        final literalCandidate = path.join(
          'media',
          systemFolderName,
          imageType,
          '$mediaName.$extension',
        );
        if (File(literalCandidate).existsSync()) return literalCandidate;
      }
    }

    final fallbackBase = _stripRomExtension(lookupNames.first);
    return path.join('media', systemFolderName, imageType, '$fallbackBase.png');
  }

  /// Resolves the local PDF manual for this game.
  ///
  /// Manuals follow the same media-key rules as artwork: MeloNX virtual games
  /// prefer their stable Title ID, while regular ROMs use the ROM filename
  /// without its system-specific extension. The canonical location is
  /// `media/<system>/manuals/<key>.pdf`.
  String getManualPath(String systemFolderName, [FileProvider? fileProvider]) {
    final lookupNames = _mediaLookupNames();

    if (fileProvider != null && fileProvider.isInitialized) {
      for (final mediaName in lookupNames) {
        final candidate = fileProvider.getMediaPath(
          systemFolderName,
          'manuals',
          mediaName,
          'pdf',
        );
        if (File(candidate).existsSync()) return candidate;

        final literalCandidate = path.join(
          fileProvider.getMediaDirectoryPath(),
          systemFolderName,
          'manuals',
          '$mediaName.pdf',
        );
        if (File(literalCandidate).existsSync()) return literalCandidate;
      }

      return fileProvider.getMediaPath(
        systemFolderName,
        'manuals',
        lookupNames.first,
        'pdf',
      );
    }

    for (final mediaName in lookupNames) {
      final baseName = _stripRomExtension(mediaName);
      final candidate = path.join(
        'media',
        systemFolderName,
        'manuals',
        '$baseName.pdf',
      );
      if (File(candidate).existsSync()) return candidate;

      final literalCandidate = path.join(
        'media',
        systemFolderName,
        'manuals',
        '$mediaName.pdf',
      );
      if (File(literalCandidate).existsSync()) return literalCandidate;
    }

    return path.join(
      'media',
      systemFolderName,
      'manuals',
      '${_stripRomExtension(lookupNames.first)}.pdf',
    );
  }

  /// Sanitizes a ROM filename by stripping common extensions while preserving
  /// potential version strings (e.g., 'v1.2'). Delegates to the single canonical
  /// implementation in [FileProvider] so extension handling stays consistent
  /// between the two (diverging copies would desync ES-DE media keys).
  static String _stripRomExtension(String name) =>
      FileProvider.stripRomExtension(name);

  /// Verifies if a screenshot exists for this game.
  Future<bool> hasScreenshot(
    String systemFolderName, [
    FileProvider? fileProvider,
  ]) async {
    final screenshotPath = getScreenshotPath(systemFolderName, fileProvider);
    if (fileProvider != null && fileProvider.isInitialized) {
      return await fileProvider.fileExists(screenshotPath);
    }
    return File(screenshotPath).existsSync();
  }

  /// Resolves the absolute path to the game's preview video.
  ///
  /// Uses the same media-key priority as images. This is important for MeloNX
  /// virtual rows: ScreenScraper stores videos under the Nintendo Switch
  /// Title ID (for example `01006a800016e000.mp4`), while the database may use
  /// a synthetic ROM name such as `01006a800016e000.melonx`.
  String getVideoPath(String systemFolderName, [FileProvider? fileProvider]) {
    final lookupNames = _mediaLookupNames();

    if (fileProvider != null && fileProvider.isInitialized) {
      final cacheKey =
          'vid|$systemFolderName|$romname|${titleId ?? ''}|${romPath ?? ''}';
      return fileProvider.resolveCachedMedia(cacheKey, () {
        // First resolve NeoStation's own media directory. For MeloNX the Title ID
        // is tried first, matching the key used by the ScreenScraper downloader.
        for (final mediaName in lookupNames) {
          final candidate = fileProvider.getVideoPath(
            systemFolderName,
            mediaName,
          );
          if (File(candidate).existsSync()) {
            return (path: candidate, exists: true);
          }

          // Literal fallback for keys that FileProvider must not transform.
          final literalCandidate = path.join(
            fileProvider.getMediaDirectoryPath(),
            systemFolderName,
            'videos',
            '$mediaName.mp4',
          );
          if (File(literalCandidate).existsSync()) {
            return (path: literalCandidate, exists: true);
          }
        }

        // Keep ES-DE as a fallback based on the actual ROM filename.
        final esde = fileProvider.getEsdeVideoPath(systemFolderName, romname);
        if (esde != null && File(esde).existsSync()) {
          return (path: esde, exists: true);
        }

        // Return the canonical NeoStation path even if the file does not exist
        // yet, so media caching and later downloads use the same Title-ID key.
        return (
          path: fileProvider.getVideoPath(systemFolderName, lookupNames.first),
          exists: false,
        );
      }).path;
    }

    // Manual filesystem lookup logic mirrors getImagePath().
    for (final mediaName in lookupNames) {
      final baseName = _stripRomExtension(mediaName);
      final candidate = path.join(
        'media',
        systemFolderName,
        'videos',
        '$baseName.mp4',
      );
      if (File(candidate).existsSync()) return candidate;

      final literalCandidate = path.join(
        'media',
        systemFolderName,
        'videos',
        '$mediaName.mp4',
      );
      if (File(literalCandidate).existsSync()) return literalCandidate;
    }

    final fallbackBase = _stripRomExtension(lookupNames.first);
    return path.join('media', systemFolderName, 'videos', '$fallbackBase.mp4');
  }

  /// Verifies if a preview video exists for this game.
  Future<bool> hasVideo(
    String systemFolderName, [
    FileProvider? fileProvider,
  ]) async {
    final videoPath = getVideoPath(systemFolderName, fileProvider);
    if (fileProvider != null && fileProvider.isInitialized) {
      return await fileProvider.fileExists(videoPath);
    }
    return File(videoPath).existsSync();
  }

  /// Returns the release year (extracted if the field contains a full date).
  String get formattedYear {
    if (year.contains('-')) {
      return year.split('-').first;
    }
    return year;
  }

  /// Converts the numeric rating into a list of booleans representing stars.
  List<bool> get ratingStars {
    List<bool> stars = [];
    for (int i = 0; i < 5; i++) {
      stars.add(i < rating.round());
    }
    return stars;
  }

  /// Retrieves the game description for the given [languageCode].
  ///
  /// Implements a fallback hierarchy to ensure content is displayed if the
  /// preferred language is unavailable.
  String getDescriptionForLanguage(String languageCode) {
    if (descriptions == null || descriptions!.isEmpty) return '';

    const defaultLanguageHierarchy = ['en', 'es', 'fr', 'de', 'it', 'pt', 'jp'];

    if (languageCode.isNotEmpty) {
      final requestedDescription = descriptions![languageCode];
      if (requestedDescription != null && requestedDescription.isNotEmpty) {
        return requestedDescription;
      }
    }

    for (final lang in defaultLanguageHierarchy) {
      if (languageCode.isNotEmpty && lang == languageCode) continue;
      final description = descriptions![lang];
      if (description != null && description.isNotEmpty) {
        return description;
      }
    }

    for (final desc in descriptions!.values) {
      if (desc != null && desc.isNotEmpty) return desc;
    }

    return '';
  }

  @override
  String toString() {
    return 'GameModel(romname: $romname, name: $name, year: $formattedYear, system: $systemRealName)';
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is GameModel &&
        other.romname == romname &&
        other.romPath == romPath;
  }

  @override
  int get hashCode => romname.hashCode ^ romPath.hashCode;
}
