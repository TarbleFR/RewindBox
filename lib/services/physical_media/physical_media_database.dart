import 'dart:ui' show Color;

import 'package:flutter/foundation.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/services/game_box/game_box_regions.dart';
import 'package:neostation/services/game_box/game_box_rom_id.dart';
import 'package:neostation/services/game_box/game_box_sources.dart';
import 'package:neostation/services/physical_media/physical_media_catalog.dart';
import 'package:neostation/services/physical_media/physical_media_sources.dart';

/// Result of querying RewindBox's factual physical-media edition database
/// (derived from No-Intro & Redump naming/serial/format conventions, reusing
/// identifiers already known to RewindBox).
@immutable
class PhysicalMediaEditionMatch {
  const PhysicalMediaEditionMatch({
    required this.mediumKind,
    required this.mediumShape,
    required this.isDigitalOnly,
    required this.editionLabel,
    required this.matchBasis,
    this.serial,
    this.hash,
    this.region,
    this.identifierUsed,
  });

  final PhysicalMediumKind mediumKind;
  final MediumShapeSpec mediumShape;
  final bool isDigitalOnly;
  final String editionLabel;
  final PhysicalMediaMatchBasis matchBasis;
  final String? serial;
  final String? hash;
  final String? region;
  final String? identifierUsed;
}

/// Factual edition & format identification database for RewindBox.
///
/// Crucially, this classifier never relies solely on the imported ROM/image
/// file extension (for instance, `.chd` or `.iso` on PS2 can be a blue-bottom
/// CD-ROM or a silver DVD-ROM; `.nsp` on Switch or `.cia` on 3DS can be a
/// physical game card dump or a digital-only eShop title; `.iso`/folder on PS3
/// can be a Blu-ray Disc or a PSN digital release).
///
/// Priority order:
/// 1. Checksum / Hash (`game.md5` / known No-Intro or Redump digest)
/// 2. Retail Serial / Product Code / Title ID (`game.titleId`, filename/header ID)
/// 3. Normalized Title + Region tags (`(Europe)`, `(USA)`, `(Japan)`, `(CD)`…)
/// 4. Platform hardware default
abstract final class PhysicalMediaDatabase {
  // ---------------------------------------------------------------------------
  // Known PlayStation 2 CD-ROM (blue-bottom disc) retail serials (Redump)
  // and normalized title matches, because file extension (.iso/.chd) cannot
  // distinguish PS2 CD-ROM from PS2 DVD-ROM.
  // ---------------------------------------------------------------------------
  static const Set<String> _ps2BlueCdSerials = {
    // Tekken Tag Tournament
    'SLUS-20001', 'SLES-50001', 'SLPS-20015', 'SLPM-62001',
    // Ridge Racer V
    'SLUS-20002', 'SLES-50000', 'SLPS-20001',
    // Street Fighter EX3
    'SLUS-20004', 'SLES-50016', 'SLPS-20003',
    // Fantavision
    'SCUS-97105', 'SCES-50002', 'SCPS-11004',
    // SSX (2000 launch print)
    'SLUS-20095', 'SLES-50030', 'SLPS-20030',
    // TimeSplitters
    'SLUS-20090', 'SLES-50078',
    // Summoner
    'SLUS-20074', 'SLES-50075',
    // Gradius III and IV
    'SLUS-20089', 'SLES-50039', 'SLPM-62007',
    // Crazy Taxi
    'SLUS-20202', 'SLES-50215', 'SLPM-62080',
    // ICO (initial NA/JP CD release; EU was DVD/CD depending on print)
    'SCUS-97113', 'SCPS-11003',
    // Half-Life
    'SLUS-20066', 'SLES-50504', 'SLES-50505', 'SLES-50506',
    // Contra: Shattered Soldier
    'SLUS-20509', 'SLES-51226', 'SLPM-62235',
    // Rez
    'SLUS-20312', 'SLES-50643', 'SLPM-62113',
    // Harvest Moon: Save the Homeland
    'SLUS-20251', 'SLPM-62078',
    // Ring of Red
    'SLUS-20145', 'SLES-50188', 'SLPM-62023',
    // LEGO Star Wars: The Video Game
    'SLUS-21083', 'SLES-53194',
    // Unreal Tournament
    'SLUS-20034', 'SLES-50085',
    // Space Channel 5
    'SLUS-20653', 'SLES-50699', 'SLPM-62135',
    // Dynasty Warriors 2
    'SLUS-20077', 'SLES-50056', 'SLPM-62010',
    // Quake III Revolution
    'SLUS-20167', 'SLES-50126',
    // Silpheed: The Lost Planet
    'SLUS-20097', 'SLES-50230', 'SLPM-62020',
    // Gauntlet Dark Legacy
    'SLUS-20047', 'SLES-50261',
    // Wipeout Fusion (CD demos) / Parappa the Rapper 2 JP CD
    'SCPS-11011',
  };

  static const Set<String> _ps2BlueCdTitles = {
    'tekken tag tournament',
    'ridge racer v',
    'street fighter ex3',
    'fantavision',
    'timesplitters',
    'gradius iii and iv',
    'crazy taxi',
    'half life',
    'contra shattered soldier',
    'rez',
    'harvest moon save the homeland',
    'ring of red',
    'lego star wars the video game',
    'unreal tournament',
    'dynasty warriors 2',
    'quake iii revolution',
    'silpheed the lost planet',
  };

  // Known MD5 checksums for fast hash-first verification (No-Intro / Redump
  // examples used in tests & known releases).
  static const Map<String, ({PhysicalMediumKind kind, String edition, Color? shellColor})>
      _knownHashes = {
    // Tekken Tag Tournament (PS2 CD-ROM)
    'c2c25e1e48d2d9f7b2a695384b838e01': (
      kind: PhysicalMediumKind.cd,
      edition: 'CD-ROM (disque bleu PS2)',
      shellColor: null,
    ),
    // Legend of Zelda: Ocarina of Time Collector's Edition (N64 Gold cart)
    '5bd1fe107bf8106b2ab6650abecd54d6': (
      kind: PhysicalMediumKind.cartridge,
      edition: 'Cartouche N64 (Édition Or)',
      shellColor: Color(0xFFD4AF37),
    ),
    // Legend of Zelda: Majora's Mask (N64 Gold cart)
    '2a0a8acb61538235bc1094d297fb6556': (
      kind: PhysicalMediumKind.cartridge,
      edition: 'Cartouche N64 (Édition Or)',
      shellColor: Color(0xFFD4AF37),
    ),
    // Donkey Kong 64 (N64 Banana Yellow cart)
    '9ec41abf2519fc386cadd0731f6e868c': (
      kind: PhysicalMediumKind.cartridge,
      edition: 'Cartouche N64 (Jaune Banane)',
      shellColor: Color(0xFFE6C229),
    ),
  };

  // Iconic authentic cartridge shell tints (only applied when verified by
  // exact normalized title so standard games keep their authentic grey/black).
  static const Map<String, ({Color color, String edition})> _n64SpecialShells = {
    'the legend of zelda majoras mask': (
      color: Color(0xFFD4AF37),
      edition: 'Cartouche N64 (Or)',
    ),
    'donkey kong 64': (
      color: Color(0xFFE6C229),
      edition: 'Cartouche N64 (Jaune)',
    ),
    'pokemon stadium 2': (
      color: Color(0xFFCFA94A),
      edition: 'Cartouche N64 (Or / Argent)',
    ),
    'spider man': (
      color: Color(0xFFC53030),
      edition: 'Cartouche N64 (Rouge)',
    ),
    'tony hawks pro skater': (
      color: Color(0xFF2563EB),
      edition: 'Cartouche N64 (Bleue)',
    ),
    'turok 2 seeds of evil': (
      color: Color(0xFF1F2229),
      edition: 'Cartouche N64 (Noire)',
    ),
  };

  static const Map<String, ({Color color, String edition})> _gbSpecialShells = {
    'pokemon red version': (
      color: Color(0xFFC53030),
      edition: 'Cartouche Game Boy (Rouge)',
    ),
    'pokemon version rouge': (
      color: Color(0xFFC53030),
      edition: 'Cartouche Game Boy (Rouge)',
    ),
    'pokemon blue version': (
      color: Color(0xFF2563EB),
      edition: 'Cartouche Game Boy (Bleue)',
    ),
    'pokemon version bleue': (
      color: Color(0xFF2563EB),
      edition: 'Cartouche Game Boy (Bleue)',
    ),
    'pokemon yellow version': (
      color: Color(0xFFEAB308),
      edition: 'Cartouche Game Boy (Jaune)',
    ),
    'pokemon version jaune': (
      color: Color(0xFFEAB308),
      edition: 'Cartouche Game Boy (Jaune)',
    ),
    'pokemon gold version': (
      color: Color(0xFFCFA534),
      edition: 'Cartouche Game Boy Color (Or)',
    ),
    'pokemon silver version': (
      color: Color(0xFFA7B2C2),
      edition: 'Cartouche Game Boy Color (Argent)',
    ),
    'pokemon crystal version': (
      color: Color(0xFF7CC4E8),
      edition: 'Cartouche Game Boy Color (Cristal)',
    ),
    'pokemon ruby version': (
      color: Color(0xFFB91C1C),
      edition: 'Cartouche GBA (Rubis)',
    ),
    'pokemon sapphire version': (
      color: Color(0xFF1D4ED8),
      edition: 'Cartouche GBA (Saphir)',
    ),
    'pokemon emerald version': (
      color: Color(0xFF15803D),
      edition: 'Cartouche GBA (Émeraude)',
    ),
  };

  // Serial & product-code extraction patterns (Redump / No-Intro / GameTDB).
  static final RegExp _ps1Serial = RegExp(
    r'^(S[LC][EUJAP][SM]|SCED|SLED)-?(\d{5})$',
    caseSensitive: false,
  );
  static final RegExp _ps2Serial = RegExp(
    r'^(S[LC][EUJAP][SM]|PAPX|SCKA|SLKA|TCES|TCPS)-?(\d{5})$',
    caseSensitive: false,
  );
  static final RegExp _psSerialPattern = RegExp(
    r'\b(S[LC][EUJAP][SM]|SCED|SLED|PAPX|SCKA|SLKA|TCES|TCPS|B[LC][EUJAP][SM]|NP[EUJAP][A-Z0-9]|U[LC][EUJAP][SM]|P[CS]S[A-Z])[-_]?(\d{5})\b',
    caseSensitive: false,
  );
  static final RegExp _nintendo3dsSerialPattern = RegExp(
    r'\b([CK]TR-[PNMW]-[A-Z0-9]{4})\b',
    caseSensitive: false,
  );
  static final RegExp _nintendoDsSerialPattern = RegExp(
    r'\b((?:NTR|TWL)-[A-Z0-9]{4}|TWL-N-[A-Z0-9]{4})\b',
    caseSensitive: false,
  );
  static final RegExp _wiiUSerialPattern = RegExp(
    r'\b(WUP-[PN]-[A-Z0-9]{4})\b',
    caseSensitive: false,
  );
  static final RegExp _dreamcastSerialPattern = RegExp(
    r'\b((?:T-\d{4,6}[A-Z]?|MK-\d{5}|HDR-\d{4}|610-\d{4}))\b',
    caseSensitive: false,
  );
  static final RegExp _switchTitleIdPattern = RegExp(
    r'\b(0100[0-9A-F]{12})\b',
    caseSensitive: false,
  );

  static final RegExp _digitalEditionMarker = RegExp(
    r'\((?:eShop|PSN|PlayStation Store|XBLA|Xbox Live Arcade|WiiWare|DSiWare|Virtual Console|Digital|Download|Minis|Demo)\)|\[(?:eShop|PSN|XBLA|Digital)\]',
    caseSensitive: false,
  );
  static final RegExp _cdMarker = RegExp(
    r'\((?:CD|CD-ROM|Blue Disc|MIL-CD)\)|\[CD\]',
    caseSensitive: false,
  );
  static final RegExp _dvdMarker = RegExp(
    r'\((?:DVD|DVD-ROM|DVD-5|DVD-9)\)|\[DVD\]',
    caseSensitive: false,
  );

  /// Identifies the original physical medium (or digital-only edition) of
  /// [game] on [systemId], strictly prioritizing:
  /// 1. Hash (MD5/CRC32)
  /// 2. Serial / Product Code / Title ID
  /// 3. Normalized Title + Region
  /// 4. Platform default (never trusting file extension alone)
  static PhysicalMediaEditionMatch identify({
    required GameModel game,
    required String? systemId,
    List<String> manifestRegions = const <String>[],
  }) {
    final normalizedSys = (systemId ?? game.systemId ?? game.systemFolderName ?? '')
        .trim()
        .toLowerCase();
    final profile = PhysicalMediaCatalog.profileFor(normalizedSys);
    final hash = _cleanHash(game.raHash);
    final serial = extractSerial(game, normalizedSys);
    final region = extractRegion(
      game: game,
      systemId: normalizedSys,
      serial: serial,
      manifestRegions: manifestRegions,
    );
    final normTitle = GameTdb.normalizeTitle(
      game.name.isNotEmpty
          ? game.name
          : (game.titleName?.isNotEmpty == true ? game.titleName! : game.realname),
    );
    final metadataBlob =
        '${game.name} ${game.titleName ?? ''} ${game.realname} ${game.romname} ${game.titleId ?? ''}';

    // 1) Pure digital-only platform (PICO-8, TIC-80, WASM-4, Game & Watch,
    //    PSP Minis, Steam, etc.)
    if (profile.defaultMedium == PhysicalMediumKind.digital) {
      return PhysicalMediaEditionMatch(
        mediumKind: PhysicalMediumKind.digital,
        mediumShape: profile.mediumShape,
        isDigitalOnly: true,
        editionLabel: 'Édition numérique (${profile.displayName})',
        matchBasis: serial != null
            ? PhysicalMediaMatchBasis.serial
            : PhysicalMediaMatchBasis.platformDefault,
        serial: serial,
        hash: hash,
        region: region,
        identifierUsed: serial ?? hash ?? normalizedSys,
      );
    }

    // 2) Priority 1: Checksum / Hash lookup (No-Intro / Redump)
    if (hash != null) {
      final hashHit = _knownHashes[hash];
      if (hashHit != null) {
        var shape = _shapeForKind(profile, hashHit.kind, region: region);
        if (hashHit.shellColor != null) {
          shape = shape.copyWith(bodyColor: hashHit.shellColor);
        }
        return PhysicalMediaEditionMatch(
          mediumKind: hashHit.kind,
          mediumShape: shape,
          isDigitalOnly: hashHit.kind == PhysicalMediumKind.digital,
          editionLabel: hashHit.edition,
          matchBasis: PhysicalMediaMatchBasis.hash,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: 'md5:$hash',
        );
      }
    }

    // 3) Priority 2: Serial / Product Code / Title ID edition classification
    if (serial != null) {
      final serialMatch = _classifyBySerial(
        profile: profile,
        systemId: normalizedSys,
        serial: serial,
        hash: hash,
        region: region,
        metadataBlob: metadataBlob,
      );
      if (serialMatch != null) return serialMatch;
    }

    // 4) Priority 3: Title, region & explicit edition metadata (NOT file ext)
    // 4a. Digital-only edition markers on hybrid consoles (eShop, PSN, XBLA,
    //     WiiWare, DSiWare, Virtual Console).
    if (profile.supportedMedia.contains(PhysicalMediumKind.digital) &&
        _digitalEditionMarker.hasMatch(metadataBlob)) {
      return PhysicalMediaEditionMatch(
        mediumKind: PhysicalMediumKind.digital,
        mediumShape: _digitalShapeFor(profile),
        isDigitalOnly: true,
        editionLabel: _digitalEditionLabel(normalizedSys),
        matchBasis: PhysicalMediaMatchBasis.titleAndRegion,
        serial: serial,
        hash: hash,
        region: region,
        identifierUsed: normTitle.isNotEmpty ? normTitle : game.romname,
      );
    }

    // 4b. PS2 CD-ROM (blue disc) vs DVD-ROM by Redump title or explicit tag
    if (profile.id == 'ps2') {
      if (_cdMarker.hasMatch(metadataBlob) ||
          _ps2BlueCdTitles.contains(normTitle)) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.cd,
          mediumShape: PhysicalMediaCatalog.shapePs2CdBlue,
          isDigitalOnly: false,
          editionLabel: 'CD-ROM PS2 (disque bleu)',
          matchBasis: PhysicalMediaMatchBasis.titleAndRegion,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: normTitle,
        );
      }
      if (_dvdMarker.hasMatch(metadataBlob)) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.dvd,
          mediumShape: PhysicalMediaCatalog.shapePs2Dvd,
          isDigitalOnly: false,
          editionLabel: 'DVD-ROM PS2',
          matchBasis: PhysicalMediaMatchBasis.titleAndRegion,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: normTitle,
        );
      }
    }

    // 4c. Dreamcast MIL-CD / Homebrew CD vs standard GD-ROM
    if (profile.id == 'dc' && _cdMarker.hasMatch(metadataBlob)) {
      return PhysicalMediaEditionMatch(
        mediumKind: PhysicalMediumKind.cd,
        mediumShape: PhysicalMediaCatalog.shapeStandardCd.copyWith(
          shapeId: 'dc_mil_cd',
          accentColor: const Color(0xFFF97316),
        ),
        isDigitalOnly: false,
        editionLabel: 'CD-ROM Dreamcast (MIL-CD)',
        matchBasis: PhysicalMediaMatchBasis.titleAndRegion,
        serial: serial,
        hash: hash,
        region: region,
        identifierUsed: normTitle,
      );
    }

    // 4d. SNES regional cartridge silhouette (North American squared vs PAL/JP curved)
    if (profile.id == 'snes') {
      final isNorthAmerica = region == 'us' || region == 'ca';
      final shape = isNorthAmerica
          ? PhysicalMediaCatalog.shapeSnesCartUs
          : PhysicalMediaCatalog.shapeSnesCartPal;
      final label = normalizedSys == 'sfc' || region == 'jp'
          ? 'Cartouche Super Famicom'
          : isNorthAmerica
              ? 'Cartouche SNES (NTSC-U)'
              : 'Cartouche Super Nintendo (PAL)';
      return PhysicalMediaEditionMatch(
        mediumKind: PhysicalMediumKind.cartridge,
        mediumShape: shape,
        isDigitalOnly: false,
        editionLabel: label,
        matchBasis: region != null
            ? PhysicalMediaMatchBasis.titleAndRegion
            : PhysicalMediaMatchBasis.platformDefault,
        serial: serial,
        hash: hash,
        region: region,
        identifierUsed: region ?? normalizedSys,
      );
    }

    // 4e. Iconic verified N64 / GB / GBC / GBA retail cartridge shell colors
    if (profile.id == 'n64') {
      final special = _n64SpecialShells[normTitle];
      if (special != null) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.cartridge,
          mediumShape: profile.mediumShape.copyWith(bodyColor: special.color),
          isDigitalOnly: false,
          editionLabel: special.edition,
          matchBasis: PhysicalMediaMatchBasis.titleAndRegion,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: normTitle,
        );
      }
    }
    if (profile.id == 'gb' || profile.id == 'gbc' || profile.id == 'gba') {
      final special = _gbSpecialShells[normTitle];
      if (special != null) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.cartridge,
          mediumShape: profile.mediumShape.copyWith(bodyColor: special.color),
          isDigitalOnly: false,
          editionLabel: special.edition,
          matchBasis: PhysicalMediaMatchBasis.titleAndRegion,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: normTitle,
        );
      }
    }

    // 5) Priority 4: Platform default (still recording hash/serial/region if present)
    final basis = hash != null
        ? PhysicalMediaMatchBasis.hash
        : serial != null
            ? PhysicalMediaMatchBasis.serial
            : (region != null || normTitle.isNotEmpty)
                ? PhysicalMediaMatchBasis.titleAndRegion
                : PhysicalMediaMatchBasis.platformDefault;
    return PhysicalMediaEditionMatch(
      mediumKind: profile.defaultMedium,
      mediumShape: _shapeForKind(profile, profile.defaultMedium, region: region),
      isDigitalOnly: profile.defaultMedium == PhysicalMediumKind.digital,
      editionLabel: defaultEditionLabel(profile, normalizedSys),
      matchBasis: basis,
      serial: serial,
      hash: hash,
      region: region,
      identifierUsed: hash != null
          ? 'md5:$hash'
          : serial ?? (region != null ? '$normTitle ($region)' : normalizedSys),
    );
  }

  /// Extracts a normalized retail serial / product code / Title ID from
  /// RewindBox's existing fields (`game.titleId`, `game.romname`, `game.name`).
  static String? extractSerial(GameModel game, String systemId) {
    final explicit = game.titleId?.trim().toUpperCase();
    if (explicit != null && explicit.isNotEmpty) {
      return explicit.replaceAll('_', '-');
    }
    final sources = [game.romname, game.name, game.titleName ?? '', game.realname];
    final romPlatform = switch (systemId) {
      'gc' || 'gamecube' || 'wii' => 'wii',
      'wiiu' => 'wiiu',
      '3ds' || 'n3ds' => '3ds',
      'ds' || 'nds' => 'ds',
      'gba' => 'gba',
      _ => null,
    };
    for (final text in sources) {
      if (text.isEmpty) continue;
      final ps = _psSerialPattern.firstMatch(text);
      if (ps != null) {
        return '${ps.group(1)!.toUpperCase()}-${ps.group(2)!}';
      }
      final n3ds = _nintendo3dsSerialPattern.firstMatch(text);
      if (n3ds != null) return n3ds.group(1)!.toUpperCase();
      final nds = _nintendoDsSerialPattern.firstMatch(text);
      if (nds != null) return nds.group(1)!.toUpperCase();
      final wiiu = _wiiUSerialPattern.firstMatch(text);
      if (wiiu != null) return wiiu.group(1)!.toUpperCase();
      if (systemId == 'dc' || systemId == 'dreamcast') {
        final dc = _dreamcastSerialPattern.firstMatch(text);
        if (dc != null) return dc.group(1)!.toUpperCase();
      }
      if (systemId == 'switch' || systemId == 'switch2') {
        final sw = _switchTitleIdPattern.firstMatch(text);
        if (sw != null) return sw.group(1)!.toUpperCase();
      }
      if (romPlatform != null) {
        final bracketId = GameBoxRomId.fromFileName(text, romPlatform) ??
            (romPlatform == 'wii' ? GameBoxRomId.fromFileName(text, 'ds') : null);
        if (bracketId != null && bracketId.length >= 4) {
          return bracketId.toUpperCase();
        }
      }
    }
    return null;
  }

  /// Extracts region code (`eu`, `fr`, `us`, `jp`, `wor`…) reusing RewindBox's
  /// existing `GameTdb`, `GameBoxRomId` and `GameBoxRegions` parsers.
  static String? extractRegion({
    required GameModel game,
    required String systemId,
    String? serial,
    List<String> manifestRegions = const <String>[],
  }) {
    if (manifestRegions.isNotEmpty) {
      return manifestRegions.first.toLowerCase();
    }
    if (serial != null) {
      final compact = serial.replaceAll('-', '');
      if (GameTdb.ps3Id.hasMatch(compact)) {
        final ps3Regions = GameTdb.regionsOfPs3Serial(compact);
        if (ps3Regions.isNotEmpty) return ps3Regions.first;
      }
      if (_psSerialPattern.hasMatch(serial)) {
        final prefix = serial.split('-').first;
        if (prefix.length >= 3) {
          final regChar = prefix[2];
          if (regChar == 'E') return 'eu';
          if (regChar == 'U') return 'us';
          if (regChar == 'J' || regChar == 'P') return 'jp';
          if (regChar == 'A' || regChar == 'H') return 'asi';
          if (regChar == 'K') return 'kr';
        }
      }
      if (compact.length == 4 || compact.length == 6) {
        final nintendoRegions = GameBoxRomId.regionsOf(compact);
        if (nintendoRegions.isNotEmpty) return nintendoRegions.first;
      }
    }
    final fromRom = GameBoxRegions.fromFileName(game.romname);
    if (fromRom.isNotEmpty) return fromRom.first;
    final fromName = GameBoxRegions.fromFileName(game.name);
    if (fromName.isNotEmpty) return fromName.first;
    return null;
  }

  static PhysicalMediaEditionMatch? _classifyBySerial({
    required ConsoleLaunchProfile profile,
    required String systemId,
    required String serial,
    required String? hash,
    required String? region,
    required String metadataBlob,
  }) {
    final compact = serial.replaceAll('-', '').toUpperCase();

    // PlayStation 3: BL*/BC* = Blu-ray Disc, NP* = PSN digital-only
    if (profile.id == 'ps3') {
      if (compact.startsWith('NP')) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.digital,
          mediumShape: _digitalShapeFor(profile),
          isDigitalOnly: true,
          editionLabel: 'Édition numérique PSN (PS3)',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: serial,
        );
      }
      if (compact.startsWith('BL') || compact.startsWith('BC')) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.bluRay,
          mediumShape: PhysicalMediaCatalog.shapePs3BluRay,
          isDigitalOnly: false,
          editionLabel: 'Disque Blu-ray PS3',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: serial,
        );
      }
    }

    // PlayStation Portable: UL*/UC* = UMD, NP* = PSN digital-only
    if (profile.id == 'psp') {
      if (compact.startsWith('NP')) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.digital,
          mediumShape: _digitalShapeFor(profile),
          isDigitalOnly: true,
          editionLabel: 'Édition numérique PSN (PSP)',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: serial,
        );
      }
      if (compact.startsWith('UL') || compact.startsWith('UC')) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.umd,
          mediumShape: PhysicalMediaCatalog.shapePspUmd,
          isDigitalOnly: false,
          editionLabel: 'UMD PlayStation Portable',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: serial,
        );
      }
    }

    // PlayStation 2: Redump serial distinguishes blue-bottom CD-ROM vs silver DVD
    if (profile.id == 'ps2') {
      final normalizedPs2 = _normalizePsSerial(serial, isPs2: true);
      if (normalizedPs2 != null) {
        if (_ps2BlueCdSerials.contains(normalizedPs2) ||
            _cdMarker.hasMatch(metadataBlob)) {
          return PhysicalMediaEditionMatch(
            mediumKind: PhysicalMediumKind.cd,
            mediumShape: PhysicalMediaCatalog.shapePs2CdBlue,
            isDigitalOnly: false,
            editionLabel: 'CD-ROM PS2 (disque bleu)',
            matchBasis: PhysicalMediaMatchBasis.serial,
            serial: normalizedPs2,
            hash: hash,
            region: region,
            identifierUsed: normalizedPs2,
          );
        }
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.dvd,
          mediumShape: PhysicalMediaCatalog.shapePs2Dvd,
          isDigitalOnly: false,
          editionLabel: 'DVD-ROM PS2',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: normalizedPs2,
          hash: hash,
          region: region,
          identifierUsed: normalizedPs2,
        );
      }
    }

    // PlayStation 1: retail black-bottom CD-ROM
    if (profile.id == 'ps1') {
      final normalizedPs1 = _normalizePsSerial(serial, isPs2: false);
      if (normalizedPs1 != null) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.cd,
          mediumShape: PhysicalMediaCatalog.shapePs1Cd,
          isDigitalOnly: false,
          editionLabel: 'CD-ROM PlayStation (disque noir)',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: normalizedPs1,
          hash: hash,
          region: region,
          identifierUsed: normalizedPs1,
        );
      }
    }

    // Nintendo 3DS: CTR-P-* / KTR-P-* = Game Card, CTR-N-* / CTR-W-* = eShop
    if (profile.id == '3ds') {
      if (serial.startsWith('CTR-N-') ||
          serial.startsWith('CTR-W-') ||
          serial.startsWith('KTR-N-')) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.digital,
          mediumShape: _digitalShapeFor(profile),
          isDigitalOnly: true,
          editionLabel: 'Édition numérique Nintendo eShop (3DS)',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: serial,
        );
      }
      if (serial.startsWith('CTR-P-') || serial.startsWith('KTR-P-')) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.gameCard,
          mediumShape: PhysicalMediaCatalog.shape3dsCard,
          isDigitalOnly: false,
          editionLabel: 'Carte de jeu Nintendo 3DS',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: serial,
        );
      }
    }

    // Nintendo DS: TWL-N-* = DSiWare digital-only
    if (profile.id == 'ds' && serial.startsWith('TWL-N-')) {
      return PhysicalMediaEditionMatch(
        mediumKind: PhysicalMediumKind.digital,
        mediumShape: _digitalShapeFor(profile),
        isDigitalOnly: true,
        editionLabel: 'Édition numérique DSiWare',
        matchBasis: PhysicalMediaMatchBasis.serial,
        serial: serial,
        hash: hash,
        region: region,
        identifierUsed: serial,
      );
    }

    // Nintendo Wii: 4-char W*/F*/J*/N*/E*/L* = WiiWare / Virtual Console digital;
    // 6-char R*/S* = Optical Disc
    if (profile.id == 'wii') {
      if (compact.length == 4 &&
          RegExp(r'^[WFJNELPQCH]').hasMatch(compact)) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.digital,
          mediumShape: _digitalShapeFor(profile),
          isDigitalOnly: true,
          editionLabel: 'Édition numérique WiiWare / Console Virtuelle',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: serial,
        );
      }
      if (compact.length == 6 &&
          (compact.startsWith('R') || compact.startsWith('S'))) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.dvd,
          mediumShape: PhysicalMediaCatalog.shapeWiiOptical,
          isDigitalOnly: false,
          editionLabel: 'Disque optique Wii',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: serial,
        );
      }
    }

    // Nintendo Wii U: WUP-N-* = eShop digital, WUP-P-* = Optical Disc
    if (profile.id == 'wiiu') {
      if (serial.startsWith('WUP-N-')) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.digital,
          mediumShape: _digitalShapeFor(profile),
          isDigitalOnly: true,
          editionLabel: 'Édition numérique Nintendo eShop (Wii U)',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: serial,
        );
      }
      if (serial.startsWith('WUP-P-')) {
        return PhysicalMediaEditionMatch(
          mediumKind: PhysicalMediumKind.dvd,
          mediumShape: PhysicalMediaCatalog.shapeWiiUOptical,
          isDigitalOnly: false,
          editionLabel: 'Disque optique Wii U',
          matchBasis: PhysicalMediaMatchBasis.serial,
          serial: serial,
          hash: hash,
          region: region,
          identifierUsed: serial,
        );
      }
    }

    // Nintendo GameCube: 6-char G*/D* = 80 mm Mini-DVD
    if (profile.id == 'gc' &&
        compact.length == 6 &&
        (compact.startsWith('G') || compact.startsWith('D'))) {
      return PhysicalMediaEditionMatch(
        mediumKind: PhysicalMediumKind.miniDvd,
        mediumShape: PhysicalMediaCatalog.shapeGameCubeMiniDvd,
        isDigitalOnly: false,
        editionLabel: 'Mini-DVD GameCube (80 mm)',
        matchBasis: PhysicalMediaMatchBasis.serial,
        serial: serial,
        hash: hash,
        region: region,
        identifierUsed: serial,
      );
    }

    // Dreamcast: T-/MK-/HDR-/610- = GD-ROM
    if (profile.id == 'dc' && _dreamcastSerialPattern.hasMatch(serial)) {
      return PhysicalMediaEditionMatch(
        mediumKind: PhysicalMediumKind.gdRom,
        mediumShape: PhysicalMediaCatalog.shapeDreamcastGdRom,
        isDigitalOnly: false,
        editionLabel: 'GD-ROM Dreamcast',
        matchBasis: PhysicalMediaMatchBasis.serial,
        serial: serial,
        hash: hash,
        region: region,
        identifierUsed: serial,
      );
    }

    return null;
  }

  static MediumShapeSpec _shapeForKind(
    ConsoleLaunchProfile profile,
    PhysicalMediumKind kind, {
    String? region,
  }) {
    if (kind == PhysicalMediumKind.digital) return _digitalShapeFor(profile);
    if (profile.id == 'ps2' && kind == PhysicalMediumKind.cd) {
      return PhysicalMediaCatalog.shapePs2CdBlue;
    }
    if (profile.id == 'snes' && (region == 'us' || region == 'ca')) {
      return PhysicalMediaCatalog.shapeSnesCartUs;
    }
    return profile.mediumShape;
  }

  static MediumShapeSpec _digitalShapeFor(ConsoleLaunchProfile profile) =>
      PhysicalMediaCatalog.shapeDigitalBadge.copyWith(
        shapeId: '${profile.id}_digital',
        bodyColor: Color.lerp(profile.consoleBodyColor, const Color(0xFF0F172A), 0.45)!,
        accentColor: profile.consoleAccentColor,
      );

  static String _digitalEditionLabel(String systemId) => switch (systemId) {
        'ps3' || 'psp' || 'vita' => 'Édition numérique PSN',
        'switch' || 'switch2' || '3ds' || 'wiiu' => 'Édition numérique eShop',
        'wii' => 'Édition numérique WiiWare',
        'ds' => 'Édition numérique DSiWare',
        'xbox360' => 'Édition numérique XBLA',
        _ => 'Édition numérique',
      };

  static String defaultEditionLabel(
    ConsoleLaunchProfile profile,
    String systemId,
  ) {
    final name = PhysicalMediaCatalog.displayNameFor(systemId);
    return switch (profile.defaultMedium) {
      PhysicalMediumKind.cartridge => 'Cartouche $name',
      PhysicalMediumKind.gameCard => 'Carte de jeu $name',
      PhysicalMediumKind.cd => profile.id == 'ps1'
          ? 'CD-ROM PlayStation (disque noir)'
          : 'CD-ROM $name',
      PhysicalMediumKind.dvd =>
        profile.id == 'ps2' ? 'DVD-ROM PS2' : 'Disque optique $name',
      PhysicalMediumKind.miniDvd => 'Mini-DVD GameCube (80 mm)',
      PhysicalMediumKind.gdRom => 'GD-ROM $name',
      PhysicalMediumKind.bluRay => 'Disque Blu-ray $name',
      PhysicalMediumKind.umd => 'UMD PlayStation Portable',
      PhysicalMediumKind.huCard => 'HuCard / TurboChip',
      PhysicalMediumKind.floppyDisk =>
        profile.id == 'fds' ? 'Quick Disk Famicom Disk System' : 'Disquette $name',
      PhysicalMediumKind.cassette => 'Cassette $name',
      PhysicalMediumKind.arcadeBoard => 'Carte arcade $name',
      PhysicalMediumKind.digital => 'Édition numérique ($name)',
    };
  }

  static String? _normalizePsSerial(String? raw, {required bool isPs2}) {
    if (raw == null) return null;
    final cleaned = raw.trim().toUpperCase().replaceAll('_', '-');
    final match = (isPs2 ? _ps2Serial : _ps1Serial).firstMatch(cleaned);
    if (match == null) return null;
    return '${match.group(1)}-${match.group(2)}';
  }

  static String? _cleanHash(String? raw) {
    if (raw == null) return null;
    final cleaned = raw.trim().toLowerCase();
    return cleaned.isEmpty ? null : cleaned;
  }
}
