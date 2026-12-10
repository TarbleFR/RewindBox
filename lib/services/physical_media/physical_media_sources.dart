import 'package:flutter/foundation.dart';

/// Authorized identification and artwork sources for RewindBox's physical
/// media presentation, audited source by source following Cartouche's credits
/// (`README.md#credits`) and RewindBox's own legal hygiene rules.
enum PhysicalMediaSourceId {
  /// User-supplied local artwork (`support2d` or manual import).
  /// Always takes top priority and is never overwritten automatically.
  userCustom,

  /// No-Intro & Redump identification catalogs (via libretro-database).
  /// Identification metadata only (titles, serials, checksums).
  noIntroRedump,

  /// ScreenScraper (`support-2D` cartridge, card, disc and UMD scans).
  screenScraper,

  /// LaunchBox Games Database (`Disc`, `Cart - Front` metadata & on-device
  /// image lookup).
  launchBoxGamesDb,

  /// PlayStation DataCenter (PS1/PS2 disc scans addressed by product serial).
  playStationDataCenter,

  /// GameTDB (`disc` and `label` scans for Wii, GameCube, Wii U, DS, 3DS,
  /// PS3 and Switch, already integrated in RewindBox).
  gameTdb,

  /// RewindBox original procedural physical medium (GPL-3.0-or-later).
  /// Used whenever no authorized visual matches, and replaces Cartouche's
  /// non-reusable `n64_cart` meshes.
  proceduralGeneric,
}

/// Role of a source in the resolution pipeline.
enum PhysicalMediaSourceRole {
  userLocal,
  identification,
  visualsOnDevice,
  proceduralFallback,
}

/// How the game's physical edition and visual were matched, in priority order.
enum PhysicalMediaMatchBasis {
  /// Explicit user-imported or manually chosen artwork.
  userCustom,

  /// Matched by ROM/disc checksum (CRC32 / MD5 / SHA-1).
  hash,

  /// Matched by retail product serial or Title ID (Redump / GameTDB / header).
  serial,

  /// Matched by normalized title and edition region tags.
  titleAndRegion,

  /// Fallback to platform hardware default when no edition metadata exists.
  platformDefault,
}

/// Audited licensing and reuse policy for a single metadata or artwork source.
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

/// Source-by-source reuse registry inspected before adopting any visual or
/// catalog reference.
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
    PhysicalMediaSourceId.noIntroRedump: PhysicalMediaSourcePolicy(
      id: PhysicalMediaSourceId.noIntroRedump,
      displayName: 'No-Intro & Redump (libretro-database)',
      role: PhysicalMediaSourceRole.identification,
      licenseSummary: 'CC BY-SA 4.0 (libretro-database)',
      reuseConditions:
          'Used for factual game identification (checksums, serials, disc vs cartridge editions); attribution preserved.',
      redistributionAllowedInRepo: true,
      onDeviceFetchAllowed: true,
      attributionLine: 'Identification rules: No-Intro / Redump (CC BY-SA 4.0)',
      url: 'https://github.com/libretro/libretro-database',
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
      attributionLine: 'ScreenScraper.fr (on-device scan)',
      url: 'https://www.screenscraper.fr',
    ),
    PhysicalMediaSourceId.launchBoxGamesDb: PhysicalMediaSourcePolicy(
      id: PhysicalMediaSourceId.launchBoxGamesDb,
      displayName: 'LaunchBox Games Database',
      role: PhysicalMediaSourceRole.visualsOnDevice,
      licenseSummary: 'Public database; images remain copyright owners',
      reuseConditions:
          'On-device download only for disc/cartridge artwork (`Disc`, `Cart - Front`). Never redistribute images in the repository.',
      redistributionAllowedInRepo: false,
      onDeviceFetchAllowed: true,
      attributionLine: 'LaunchBox Games Database (on-device scan)',
      url: 'https://gamesdb.launchbox-app.com',
    ),
    PhysicalMediaSourceId.playStationDataCenter: PhysicalMediaSourcePolicy(
      id: PhysicalMediaSourceId.playStationDataCenter,
      displayName: 'PlayStation DataCenter',
      role: PhysicalMediaSourceRole.visualsOnDevice,
      licenseSummary: 'Images remain copyright owners',
      reuseConditions:
          'On-device lookup by PS1/PS2 retail serial only. Never redistribute scans or scrape in bulk.',
      redistributionAllowedInRepo: false,
      onDeviceFetchAllowed: true,
      attributionLine: 'PlayStation DataCenter (on-device serial scan)',
      url: 'https://psxdatacenter.com',
    ),
    PhysicalMediaSourceId.gameTdb: PhysicalMediaSourcePolicy(
      id: PhysicalMediaSourceId.gameTdb,
      displayName: 'GameTDB',
      role: PhysicalMediaSourceRole.visualsOnDevice,
      licenseSummary: 'Community database; images remain copyright owners',
      reuseConditions:
          'On-device download by Nintendo/PS3 product ID (`disc`, `label`). Already integrated in RewindBox.',
      redistributionAllowedInRepo: false,
      onDeviceFetchAllowed: true,
      attributionLine: 'GameTDB (on-device product ID scan)',
      url: 'https://www.gametdb.com',
    ),
    PhysicalMediaSourceId.proceduralGeneric: PhysicalMediaSourcePolicy(
      id: PhysicalMediaSourceId.proceduralGeneric,
      displayName: 'RewindBox Procedural Media',
      role: PhysicalMediaSourceRole.proceduralFallback,
      licenseSummary: 'GPL-3.0-or-later (original RewindBox models)',
      reuseConditions:
          '100% original procedural Dart/Flutter models authored for RewindBox. Replaces Cartouche non-reusable `n64_cart` meshes.',
      redistributionAllowedInRepo: true,
      onDeviceFetchAllowed: false,
      attributionLine: 'RewindBox original procedural model (GPL-3.0-or-later)',
      url: 'https://github.com/TarbleFR/RewindBox',
    ),
  };

  static PhysicalMediaSourcePolicy policyOf(PhysicalMediaSourceId id) =>
      policies[id]!;

  /// Preferred on-device visual lookup order by medium family, inspired by
  /// Cartouche's ranking while always placing user custom media first and
  /// procedural console-faithful fallback last.
  static List<PhysicalMediaSourceId> visualPriorityFor({
    required bool isOpticalOrUmd,
    required bool isPlayStationDisc,
  }) {
    if (isPlayStationDisc) {
      return const [
        PhysicalMediaSourceId.userCustom,
        PhysicalMediaSourceId.playStationDataCenter,
        PhysicalMediaSourceId.launchBoxGamesDb,
        PhysicalMediaSourceId.screenScraper,
        PhysicalMediaSourceId.gameTdb,
        PhysicalMediaSourceId.proceduralGeneric,
      ];
    }
    if (isOpticalOrUmd) {
      return const [
        PhysicalMediaSourceId.userCustom,
        PhysicalMediaSourceId.gameTdb,
        PhysicalMediaSourceId.launchBoxGamesDb,
        PhysicalMediaSourceId.screenScraper,
        PhysicalMediaSourceId.proceduralGeneric,
      ];
    }
    return const [
      PhysicalMediaSourceId.userCustom,
      PhysicalMediaSourceId.screenScraper,
      PhysicalMediaSourceId.launchBoxGamesDb,
      PhysicalMediaSourceId.gameTdb,
      PhysicalMediaSourceId.proceduralGeneric,
    ];
  }

  /// Maps an existing `GameBoxFaceRecord.provider` string from `boxmeta/*.json`
  /// into a normalized [PhysicalMediaSourceId].
  static PhysicalMediaSourceId fromBoxProvider(
    String? provider, {
    bool manual = false,
  }) {
    if (manual) return PhysicalMediaSourceId.userCustom;
    return switch ((provider ?? '').trim().toLowerCase()) {
      'manual' => PhysicalMediaSourceId.userCustom,
      'screenscraper' => PhysicalMediaSourceId.screenScraper,
      'gametdb' => PhysicalMediaSourceId.gameTdb,
      'launchbox' => PhysicalMediaSourceId.launchBoxGamesDb,
      'psxdatacenter' || 'psxdc' => PhysicalMediaSourceId.playStationDataCenter,
      _ => PhysicalMediaSourceId.userCustom,
    };
  }
}

/// PlayStation DataCenter on-device serial lookup helper (PS1 / PS2 disc art).
/// Never redistributes images; computes canonical serial lookup URLs only when
/// a valid retail serial has been identified.
abstract final class PlayStationDataCenterSource {
  static final RegExp _ps1Serial = RegExp(
    r'^(S[LC][EUJAP][SM]|SCED|SLED)-?(\d{5})$',
    caseSensitive: false,
  );
  static final RegExp _ps2Serial = RegExp(
    r'^(S[LC][EUJAP][SM]|PAPX|SCKA|SLKA|TCES|TCPS)-?(\d{5})$',
    caseSensitive: false,
  );

  /// Normalizes a PS1 or PS2 serial to `PREFIX-NNNNN` (e.g. `SLES-50001`).
  static String? normalizeSerial(String? raw, {required bool isPs2}) {
    if (raw == null) return null;
    final cleaned = raw.trim().toUpperCase().replaceAll('_', '-');
    final match = (isPs2 ? _ps2Serial : _ps1Serial).firstMatch(cleaned);
    if (match == null) return null;
    return '${match.group(1)}-${match.group(2)}';
  }

  /// Region folder on PlayStation DataCenter (`NTSC-U`, `PAL`, `NTSC-J`).
  static String regionBucket(String normalizedSerial) {
    final prefix = normalizedSerial.split('-').first;
    if (prefix.endsWith('U')) return 'U';
    if (prefix.endsWith('E')) return 'P';
    if (prefix.endsWith('P') || prefix.endsWith('J') || prefix.endsWith('A')) {
      return 'J';
    }
    return 'U';
  }

  /// Canonical PlayStation DataCenter disc scan URL for a verified PS2 serial,
  /// or `null` if [serial] is not a retail PS2 disc code.
  static String? ps2DiscScanUrl(String? serial) {
    final normalized = normalizeSerial(serial, isPs2: true);
    if (normalized == null) return null;
    final bucket = regionBucket(normalized);
    return 'https://psxdatacenter.com/psx2/images2/discs/$bucket/$normalized-D.jpg';
  }

  /// Canonical PlayStation DataCenter disc scan URL for a verified PS1 serial.
  static String? ps1DiscScanUrl(String? serial) {
    final normalized = normalizeSerial(serial, isPs2: false);
    if (normalized == null) return null;
    final bucket = regionBucket(normalized);
    return 'https://psxdatacenter.com/images/cds/$bucket/$normalized-CD1.jpg';
  }
}

/// LaunchBox Games Database platform mapping for on-device artwork lookup.
abstract final class LaunchBoxGamesDbSource {
  static const Map<String, String> platformNames = {
    'nes': 'Nintendo Entertainment System',
    'fc': 'Nintendo Famicom',
    'fds': 'Nintendo Famicom Disk System',
    'snes': 'Super Nintendo Entertainment System',
    'sfc': 'Super Nintendo Entertainment System',
    'n64': 'Nintendo 64',
    'gc': 'Nintendo GameCube',
    'wii': 'Nintendo Wii',
    'wiiu': 'Nintendo Wii U',
    'switch': 'Nintendo Switch',
    'switch2': 'Nintendo Switch 2',
    'gb': 'Nintendo Game Boy',
    'gbc': 'Nintendo Game Boy Color',
    'gba': 'Nintendo Game Boy Advance',
    'ds': 'Nintendo DS',
    '3ds': 'Nintendo 3DS',
    'vb': 'Nintendo Virtual Boy',
    'ps1': 'Sony Playstation',
    'ps2': 'Sony Playstation 2',
    'ps3': 'Sony Playstation 3',
    'psp': 'Sony PSP',
    'vita': 'Sony Playstation Vita',
    'sms': 'Sega Master System',
    'md': 'Sega Genesis',
    'genesis': 'Sega Genesis',
    'mcd': 'Sega CD',
    'scd': 'Sega CD',
    '32x': 'Sega 32X',
    'sat': 'Sega Saturn',
    'dc': 'Sega Dreamcast',
    'gg': 'Sega Game Gear',
    'sg1k': 'Sega SG-1000',
    'xbox': 'Microsoft Xbox',
    'xbox360': 'Microsoft Xbox 360',
    'pce': 'NEC TurboGrafx-16',
    'tg16': 'NEC TurboGrafx-16',
    'pccd': 'NEC TurboGrafx-CD',
    'tgcd': 'NEC TurboGrafx-CD',
    'pcfx': 'NEC PC-FX',
    'neogeo': 'SNK Neo Geo AES',
    'ngcd': 'SNK Neo Geo CD',
    'ngp': 'SNK Neo Geo Pocket',
    'ngpc': 'SNK Neo Geo Pocket Color',
    'ws': 'WonderSwan',
    'wsc': 'WonderSwan Color',
    '2600': 'Atari 2600',
    '5200': 'Atari 5200',
    '7800': 'Atari 7800',
    'lynx': 'Atari Lynx',
    'jag': 'Atari Jaguar',
    'jagcd': 'Atari Jaguar CD',
    '3do': '3DO Interactive Multiplayer',
    'cdi': 'Philips CD-i',
    'cv': 'ColecoVision',
    'intv': 'Mattel Intellivision',
    'vect': 'GCE Vectrex',
  };

  static String? platformNameOf(String systemId) =>
      platformNames[systemId.trim().toLowerCase()];

  /// Preferred LaunchBox media type for a medium kind.
  static String mediaTypeFor({required bool isOpticalOrUmd}) =>
      isOpticalOrUmd ? 'Disc' : 'Cart - Front';
}

/// Provenance and attribution record attached to every resolved physical media
/// item shown in the library or launch transition.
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
    this.isGenericFallback = false,
  });

  final PhysicalMediaSourceId sourceId;
  final PhysicalMediaMatchBasis matchedBy;
  final String attribution;
  final String licenseSummary;
  final String? identifierUsed;
  final String? region;
  final bool isCustomUserImage;
  final bool isGenericFallback;

  PhysicalMediaSourcePolicy get policy =>
      PhysicalMediaSourceRegistry.policyOf(sourceId);
}
