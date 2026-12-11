import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/services/game_box/game_box_media.dart';
import 'package:neostation/services/physical_media/physical_media_catalog.dart';
import 'package:neostation/services/physical_media/physical_media_database.dart';
import 'package:neostation/services/physical_media/physical_media_sources.dart';

export 'package:neostation/services/physical_media/physical_media_catalog.dart';
export 'package:neostation/services/physical_media/physical_media_sources.dart';

/// Complete resolved physical media descriptor for a game in the library.
@immutable
class PhysicalMediaIdentity {
  const PhysicalMediaIdentity({
    required this.consoleProfile,
    required this.consoleDisplayName,
    required this.mediumKind,
    required this.mediumShape,
    required this.isDigitalOnly,
    required this.editionLabel,
    required this.provenance,
    this.serial,
    this.hash,
    this.region,
    this.supportImagePath,
  });

  final ConsoleLaunchProfile consoleProfile;
  final String consoleDisplayName;
  final PhysicalMediumKind mediumKind;
  final MediumShapeSpec mediumShape;
  final bool isDigitalOnly;
  final String editionLabel;
  final PhysicalMediaProvenance provenance;
  final String? serial;
  final String? hash;
  final String? region;

  /// Verified local scraped (`support2d`) or user custom image path, or `null`
  /// when no scraped support image exists on device yet.
  final String? supportImagePath;

  bool get hasVisualArt =>
      supportImagePath != null && supportImagePath!.isNotEmpty;

  bool get isScraped => provenance.isScraped;

  bool get isCustomUserImage => provenance.isCustomUserImage;
}

/// Resolves a game's original physical medium, edition, ScreenScraper
/// `support2d` visual path and provenance while keeping scrolling O(1) via a
/// bounded cache.
///
/// Key guarantees:
/// - Identifies console & edition metadata (cartridge, game card, CD, DVD,
///   mini-DVD, GD-ROM, UMD, Blu-ray…) without relying solely on file extension.
/// - Reuses ScreenScraper `support-2D` artwork downloaded into `support2d/`.
/// - Preserves user-supplied manual artwork (`manual: true`).
/// - Never falls back to a synthetic/generic drawn medium source.
class PhysicalMediaResolver {
  PhysicalMediaResolver._();

  static const int _maxCacheEntries = 512;
  static final Map<String, PhysicalMediaIdentity> _cache =
      <String, PhysicalMediaIdentity>{};

  static void evictAll() {
    _cache.clear();
    FileProvider.invalidateAllMediaCaches();
  }

  static void evictForGame(String romname) {
    _cache.removeWhere((key, _) => key.contains('|$romname|'));
    FileProvider.invalidateAllMediaCaches();
  }

  /// Resolves [game] synchronously for smooth 120 Hz library rendering.
  static PhysicalMediaIdentity resolve({
    required GameModel game,
    SystemModel? system,
    String? systemId,
    String? systemFolder,
    FileProvider? fileProvider,
    GameBoxLocalMedia? localMedia,
    String? customSupportImagePath,
    int artworkVersion = 0,
    bool useCache = true,
  }) {
    final resolvedSystemId = (systemId ??
            system?.id ??
            game.systemId ??
            systemFolder ??
            system?.primaryFolderName ??
            game.systemFolderName ??
            '')
        .trim()
        .toLowerCase();
    final resolvedFolder = (systemFolder ??
            ((system?.folderName == 'all' || system?.folderName == 'favorites')
                ? game.systemFolderName
                : null) ??
            system?.primaryFolderName ??
            game.systemFolderName ??
            resolvedSystemId)
        .trim();

    final cacheKey = useCache && localMedia == null && customSupportImagePath == null
        ? '${fileProvider?.getMediaDirectoryPath() ?? ''}|$resolvedSystemId|$resolvedFolder|${game.romname}|${game.raHash ?? ''}|${game.titleId ?? ''}|$artworkVersion'
        : null;
    if (cacheKey != null) {
      final hit = _cache[cacheKey];
      if (hit != null) return hit;
    }

    // Read local ScreenScraper support2d media & manifest provenance when available.
    GameBoxLocalMedia? media = localMedia;
    String? supportPath = customSupportImagePath;
    if (supportPath == null && media != null) {
      supportPath = media.support;
    } else if (supportPath == null &&
        fileProvider != null &&
        resolvedFolder.isNotEmpty) {
      if (!useCache) {
        fileProvider.invalidateMediaCache();
      }
      final candidate = game.getImagePath(
        resolvedFolder,
        GameBoxMediaFolders.support,
        fileProvider,
      );
      final exists = useCache
          ? fileProvider.cachedFileExists(candidate)
          : File(candidate).existsSync();
      if (exists) {
        supportPath = candidate;
        media = GameBoxMediaStore(fileProvider).read(game, resolvedFolder);
      }
    }
    if (supportPath != null && supportPath.isNotEmpty) {
      if (!File(supportPath).existsSync()) {
        supportPath = null;
      }
    }

    final manifestRegions = media?.manifest?.gameRegions ?? const <String>[];
    final edition = PhysicalMediaDatabase.identify(
      game: game,
      systemId: resolvedSystemId,
      manifestRegions: manifestRegions,
    );
    final profile = PhysicalMediaCatalog.profileFor(resolvedSystemId);
    final consoleDisplayName = PhysicalMediaCatalog.displayNameFor(
      resolvedSystemId,
      fallback: system?.realName,
    );

    final supportRecord = media?.recordOf(GameBoxMediaKind.support);
    final bool hasCustomOverride = customSupportImagePath != null &&
        supportPath == customSupportImagePath;

    final PhysicalMediaProvenance provenance;
    if (supportPath != null && supportPath.isNotEmpty) {
      // Plain files downloaded by ScreenScraper's batch/single scraper into
      // `support2d/` do not always carry a `boxmeta` record, so only explicit
      // manual records or caller overrides count as userCustom.
      final bool isManual =
          hasCustomOverride || (supportRecord?.manual ?? false);
      final sourceId = isManual
          ? PhysicalMediaSourceId.userCustom
          : PhysicalMediaSourceRegistry.fromBoxProvider(
              supportRecord?.provider,
              manual: false,
            );
      final policy = PhysicalMediaSourceRegistry.policyOf(sourceId);
      provenance = PhysicalMediaProvenance(
        sourceId: sourceId,
        matchedBy: isManual ? PhysicalMediaMatchBasis.userCustom : edition.matchBasis,
        attribution: supportRecord?.attribution ?? policy.attributionLine,
        licenseSummary: policy.licenseSummary,
        identifierUsed: supportRecord?.productId ?? edition.identifierUsed,
        region: supportRecord?.region ?? edition.region,
        isCustomUserImage: isManual,
      );
    } else {
      provenance = PhysicalMediaProvenance(
        sourceId: null,
        matchedBy: edition.matchBasis,
        attribution: '',
        licenseSummary: '',
        identifierUsed: edition.identifierUsed,
        region: edition.region,
        isCustomUserImage: false,
      );
    }

    final identity = PhysicalMediaIdentity(
      consoleProfile: profile,
      consoleDisplayName: consoleDisplayName,
      mediumKind: edition.mediumKind,
      mediumShape: edition.mediumShape,
      isDigitalOnly: edition.isDigitalOnly,
      editionLabel: edition.editionLabel,
      provenance: provenance,
      serial: edition.serial,
      hash: edition.hash,
      region: edition.region,
      supportImagePath: supportPath,
    );

    if (cacheKey != null) {
      if (_cache.length >= _maxCacheEntries) {
        _cache.clear();
      }
      _cache[cacheKey] = identity;
    }
    return identity;
  }
}
