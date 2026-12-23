import 'package:flutter/foundation.dart';

/// Authorized visual sources for RewindBox's physical media presentation.
///
/// Original physical media scans (cartridge, game card, CD, DVD, GameCube
/// mini-DVD, Dreamcast GD-ROM, PSP UMD, Blu-ray…) are scraped exclusively from
/// ScreenScraper (`support-2D`), while manual user-supplied artwork is always
/// preserved.
enum PhysicalMediaSourceId {
  /// User-supplied local artwork (`support2d` manual import).
  /// Always takes top priority and is never overwritten automatically.
  userCustom,

  /// ScreenScraper (`support-2D` cartridge, card, disc and UMD scans).
  screenScraper,
}

/// Role of a source in the physical media pipeline.
enum PhysicalMediaSourceRole {
  userLocal,
  visualsOnDevice,
}

/// How the game's physical edition was identified, in priority order.
enum PhysicalMediaMatchBasis {
  /// Explicit user-imported or manually chosen artwork.
  userCustom,

  /// Matched by ROM/disc checksum (CRC32 / MD5 / SHA-1).
  hash,

  /// Matched by retail product serial or Title ID (Redump / header).
  serial,

  /// Matched by normalized title and edition region tags.
  titleAndRegion,

  /// Fallback to platform hardware default when no edition metadata exists.
  platformDefault,
}

/// Audited licensing and reuse policy for a physical media visual source.
@immutable
class PhysicalMediaSourcePolicy {
  const PhysicalMediaSourcePolicy({
    required this.id,
    required this.displayName,
    required this.role,
    required this.licenseSummary,
    required this.reuseConditions,
    required this.redistributionAllowedInRepo,
    required this.onDeviceFetchAllowed,
    required this.attributionLine,
    required this.url,
  });

  final PhysicalMediaSourceId id;
  final String displayName;
  final PhysicalMediaSourceRole role;
  final String licenseSummary;
  final String reuseConditions;

  /// Whether files or database dumps from this source may be redistributed
  /// directly inside the RewindBox Git repository / IPA bundle.
  final bool redistributionAllowedInRepo;

  /// Whether RewindBox may resolve visuals from this source on-device at
  /// runtime with proper attribution.
  final bool onDeviceFetchAllowed;

  final String attributionLine;
  final String url;
}

/// Source reuse registry for physical media visuals.
abstract final class PhysicalMediaSourceRegistry {
  static const Map<PhysicalMediaSourceId, PhysicalMediaSourcePolicy> policies =
      {
    PhysicalMediaSourceId.userCustom: PhysicalMediaSourcePolicy(
      id: PhysicalMediaSourceId.userCustom,
      displayName: 'User Custom Media',
      role: PhysicalMediaSourceRole.userLocal,
      licenseSummary: 'User-owned local file',
      reuseConditions:
          'Local file supplied by the player; never overwritten by automatic lookups.',
      redistributionAllowedInRepo: false,
      onDeviceFetchAllowed: false,
      attributionLine: 'Custom user artwork (local device)',
      url: '',
    ),
    PhysicalMediaSourceId.screenScraper: PhysicalMediaSourcePolicy(
      id: PhysicalMediaSourceId.screenScraper,
      displayName: 'ScreenScraper',
      role: PhysicalMediaSourceRole.visualsOnDevice,
      licenseSummary: 'Data CC BY-NC-SA 4.0; images remain copyright owners',
      reuseConditions:
          'On-device download only via player credentials (`support-2D`). Never redistribute scraped images or CC BY-NC-SA dumps in the repository.',
      redistributionAllowedInRepo: false,
      onDeviceFetchAllowed: true,
      attributionLine: 'ScreenScraper.fr (support-2D)',
      url: 'https://www.screenscraper.fr',
    ),
  };

  static PhysicalMediaSourcePolicy policyOf(PhysicalMediaSourceId id) =>
      policies[id]!;

  /// Visual lookup order: user custom media first, then ScreenScraper
  /// `support-2D`. No procedural generic source is used.
  static List<PhysicalMediaSourceId> visualPriority() => const [
        PhysicalMediaSourceId.userCustom,
        PhysicalMediaSourceId.screenScraper,
      ];

  /// Maps an existing `GameBoxFaceRecord.provider` string from `boxmeta/*.json`
  /// into a normalized [PhysicalMediaSourceId].
  static PhysicalMediaSourceId fromBoxProvider(
    String? provider, {
    bool manual = false,
  }) {
    if (manual) return PhysicalMediaSourceId.userCustom;
    return switch ((provider ?? '').trim().toLowerCase()) {
      'manual' => PhysicalMediaSourceId.userCustom,
      _ => PhysicalMediaSourceId.screenScraper,
    };
  }
}

/// Provenance and attribution record attached to every resolved physical media
/// item shown in the library.
@immutable
class PhysicalMediaProvenance {
  const PhysicalMediaProvenance({
    required this.sourceId,
    required this.matchedBy,
    required this.attribution,
    required this.licenseSummary,
    this.identifierUsed,
    this.region,
    this.isCustomUserImage = false,
  });

  /// Visual source of the on-device `support2d` file, or `null` when the game
  /// has not been scraped yet.
  final PhysicalMediaSourceId? sourceId;
  final PhysicalMediaMatchBasis matchedBy;
  final String attribution;
  final String licenseSummary;
  final String? identifierUsed;
  final String? region;
  final bool isCustomUserImage;

  bool get hasVisualSource => sourceId != null;

  bool get isScraped => sourceId == PhysicalMediaSourceId.screenScraper;

  PhysicalMediaSourcePolicy? get policy =>
      sourceId == null ? null : PhysicalMediaSourceRegistry.policyOf(sourceId!);
}
