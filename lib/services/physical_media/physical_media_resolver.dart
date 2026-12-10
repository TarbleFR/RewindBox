import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/services/game_box/game_box_media.dart';
import 'package:neostation/services/game_box/game_box_sources.dart';
import 'package:neostation/services/physical_media/physical_media_catalog.dart';
import 'package:neostation/services/physical_media/physical_media_database.dart';
import 'package:neostation/services/physical_media/physical_media_sources.dart';

export 'package:neostation/services/physical_media/physical_media_catalog.dart';
export 'package:neostation/services/physical_media/physical_media_sources.dart';

/// Complete resolved physical media descriptor for a game in the library or
/// launch sequence.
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
    this.onDeviceCandidateUrls = const <PhysicalMediaSourceId, String>{},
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

  /// Verified local artwork path (`support2d` or user custom image), or `null`
  /// when no authorized visual exists on device (in which case the renderer
  /// shows a console-faithful generic physical medium).
  final String? supportImagePath;

  /// Authorized on-device lookup URLs (never bundled in repo) keyed by source
  /// when a retail serial/product code is known.
  final Map<PhysicalMediaSourceId, String> onDeviceCandidateUrls;

  bool get hasVisualArt =>
      supportImagePath != null && supportImagePath!.isNotEmpty;

  bool get isCustomUserImage => provenance.isCustomUserImage;

  bool get isGenericFallback => provenance.isGenericFallback;
}

/// Resolves a game's original physical medium, edition, visual art path and
/// source provenance while keeping scrolling O(1) via a bounded cache.
///
/// Key guarantees:
/// - Never relies solely on file extension to identify the edition.
/// - Reuses RewindBox's existing identifiers (`md5`, `titleId`, `boxmeta`
///   manifest, `GameBoxRomId`, `GameBoxRegions`).
/// - Always preserves user-supplied custom media (`manual: true` or local
///   `support2d` files without overwriting).
/// - Falls back to RewindBox's original procedural console-faithful medium when
///   no authorized visual matches.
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

  /// Resolves [game] synchronously for smooth 120 Hz library rendering and
  /// instant launch transition initialization.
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

    // Read local support media & manifest provenance when available.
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
      final bool isManual = hasCustomOverride ||
          (supportRecord?.manual ?? false) ||
          supportRecord == null;
      final sourceId = isManual
          ? PhysicalMediaSourceId.userCustom
          : PhysicalMediaSourceRegistry.fromBoxProvider(
              supportRecord.provider,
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
        isGenericFallback: false,
      );
    } else {
      final fallbackPolicy = PhysicalMediaSourceRegistry.policyOf(
        PhysicalMediaSourceId.proceduralGeneric,
      );
      provenance = PhysicalMediaProvenance(
        sourceId: PhysicalMediaSourceId.proceduralGeneric,
        matchedBy: edition.matchBasis,
        attribution: fallbackPolicy.attributionLine,
        licenseSummary: fallbackPolicy.licenseSummary,
        identifierUsed: edition.identifierUsed,
        region: edition.region,
        isCustomUserImage: false,
        isGenericFallback: true,
      );
    }

    final candidateUrls = _buildOnDeviceCandidateUrls(
      profile: profile,
      serial: edition.serial,
      region: edition.region,
    );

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
      onDeviceCandidateUrls: candidateUrls,
    );

    if (cacheKey != null) {
      if (_cache.length >= _maxCacheEntries) {
        _cache.clear();
      }
      _cache[cacheKey] = identity;
    }
    return identity;
  }

  /// Computes authorized on-device lookup URLs from verified serial/product IDs
  /// (never bundled or pre-downloaded into the repo).
  static Map<PhysicalMediaSourceId, String> _buildOnDeviceCandidateUrls({
    required ConsoleLaunchProfile profile,
    required String? serial,
    required String? region,
  }) {
    if (serial == null || serial.isEmpty) return const {};
    final out = <PhysicalMediaSourceId, String>{};
    if (profile.id == 'ps2') {
      final psxdc = PlayStationDataCenterSource.ps2DiscScanUrl(serial);
      if (psxdc != null) {
        out[PhysicalMediaSourceId.playStationDataCenter] = psxdc;
      }
    } else if (profile.id == 'ps1') {
      final psxdc = PlayStationDataCenterSource.ps1DiscScanUrl(serial);
      if (psxdc != null) {
        out[PhysicalMediaSourceId.playStationDataCenter] = psxdc;
      }
    }
    final tdbPlatform = GameTdb.platformOf(profile.id);
    if (tdbPlatform != null) {
      final compact = serial.replaceAll('-', '').toUpperCase();
      if (GameTdb.isListedId(tdbPlatform, compact)) {
        final lang = _gameTdbLangForRegion(region);
        final mediaFamily =
            profile.defaultMedium.isOpticalDisc ? 'disc' : 'label';
        out[PhysicalMediaSourceId.gameTdb] =
            '${GameTdb.art}/$tdbPlatform/$mediaFamily/$lang/$compact.png';
      }
    }
    return Map<PhysicalMediaSourceId, String>.unmodifiable(out);
  }

  static String _gameTdbLangForRegion(String? region) =>
      switch ((region ?? '').toLowerCase()) {
        'fr' => 'FR',
        'de' => 'DE',
        'sp' || 'es' => 'ES',
        'it' => 'IT',
        'jp' => 'JA',
        'us' || 'ca' => 'US',
        _ => 'EN',
      };
}
