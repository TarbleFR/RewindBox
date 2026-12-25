import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:archive/archive.dart' show Archive, ArchiveFile, ZipEncoder;
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:libretro_internal_bridge/libretro_internal_bridge.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../utils/bounded_concurrency.dart';
import 'bundled_controller_skins.dart';
import 'dolphin_skins.dart';
import 'libretro_overlay_converter.dart';
import 'libretro_skin_catalog_service.dart';
import 'libretro_skin_compatibility.dart';
import 'libretro_skin_remote_inspector.dart';
import 'libretro_skin_service.dart';
import 'logger_service.dart';

/// Where a catalog skin comes from. Product names, never translated.
abstract final class LibretroSkinSources {
  static const String rewindboxOriginals = 'rewindbox-originals';
  static const String provenance = 'provenance';
  static const String manicEmu = 'manic-emu';
  static const String deltaStyles = 'deltastyles';
  static const String deltaSkins = 'deltaskins';
  static const String skins4Delta = 'skins4delta';
  static const String communitySkins = 'community-skins';
  static const String pocketArch = 'pocketarch';
  static const String libretroOverlays = 'libretro-overlays';
  static const String libretroCleanOutline = 'libretro-clean-outline';
  static const String oshanotterOverlays = 'oshanotter-overlays';
  static const String slatePad = 'slatepad';
  static const String retroPieIaOverlays = 'retropie-ia-overlays';
  static const String lemuroidOverlays = 'lemuroid-overlays';
  static const String gtaforeverOverlays = 'gtaforever-overlays';

  static const List<String> all = <String>[
    rewindboxOriginals,
    provenance,
    manicEmu,
    deltaStyles,
    deltaSkins,
    skins4Delta,
    communitySkins,
    pocketArch,
    libretroOverlays,
    libretroCleanOutline,
    oshanotterOverlays,
    slatePad,
    retroPieIaOverlays,
    lemuroidOverlays,
    gtaforeverOverlays,
  ];

  static const List<String> overlaySources = <String>[
    pocketArch,
    libretroOverlays,
    libretroCleanOutline,
    oshanotterOverlays,
    slatePad,
    retroPieIaOverlays,
    lemuroidOverlays,
    gtaforeverOverlays,
  ];

  static String label(String source) => switch (source) {
        rewindboxOriginals => 'RewindBox Originals',
        provenance => 'Provenance',
        manicEmu => 'Manic EMU',
        deltaStyles => 'DeltaStyles',
        deltaSkins => 'Delta Skins',
        skins4Delta => 'Skins4Delta',
        communitySkins => 'Community Skins',
        pocketArch => 'PocketArch',
        libretroOverlays => 'Libretro overlays',
        libretroCleanOutline => 'Libretro Clean Outline',
        oshanotterOverlays => 'Oshanotter overlays',
        slatePad => 'SlatePad',
        retroPieIaOverlays => 'RetroPie overlays',
        lemuroidOverlays => 'Lemuroid overlays',
        gtaforeverOverlays => 'gtaforever00 overlays',
        _ => source,
      };
}

/// One skin of the unified catalogs: a Delta / Manic archive (Provenance's
/// catalog, which also lists DeltaStyles and Delta Skins, or the Delta
/// Skins site) or a RetroArch touch overlay (PocketArch, libretro
/// common-overlays) converted on the device.
class LibretroCatalogSkin {
  const LibretroCatalogSkin({
    required this.key,
    required this.source,
    required this.name,
    required this.consoles,
    this.author,
    this.origin,
    this.thumbnailURL,
    this.downloadCount,
    this.license,
    this.archive,
    this.overlay,
    this.excludedReason,
    this.supports,
    this.bundled,
    this.catalogSources = const <String>[],
  });

  /// Unique key: the normalized download link, or the overlay's path.
  final String key;

  /// [LibretroSkinSources] id.
  final String source;

  /// Indexes that list this file, independently of its author's host.
  final List<String> catalogSources;

  bool belongsToSource(String value) => source == value || catalogSources.contains(value);

  LibretroCatalogSkin withCatalogSources(Iterable<String> values) => LibretroCatalogSkin(
        key: key, source: source, name: name, consoles: consoles,
        author: author, origin: origin, thumbnailURL: thumbnailURL,
        downloadCount: downloadCount, license: license, archive: archive,
        overlay: overlay, excludedReason: excludedReason, supports: supports,
        bundled: bundled,
        catalogSources: values.toSet().toList(),
      );
  final String name;

  /// Consoles the catalog lists it for (verified by the native filter).
  final List<String> consoles;
  final String? author;

  /// Repository or site detail ("LitRitt/emuskins").
  final String? origin;
  final String? thumbnailURL;
  final int? downloadCount;
  final String? license;

  /// Original archive and composed previews included in the app bundle.
  final BundledControllerSkin? bundled;

  /// Delta archive entry (download and import).
  final LibretroSkinCatalogEntry? archive;

  /// RetroArch overlay (converted on the device).
  final LibretroOverlayEntry? overlay;

  /// Reason code decided from the catalog data alone
  /// (LibretroSkinCompatibility constants), null when it must be analysed.
  final String? excludedReason;

  /// Devices the creator lists ("All phones + landscape"...), shown only.
  final String? supports;

  bool isForConsole(String console) => consoles.contains(console);
}

/// One RetroArch overlay of the bundled index (assets/data/libretro_skin_overlays.json).
class LibretroOverlayEntry {
  const LibretroOverlayEntry({
    required this.id,
    required this.source,
    required this.path,
    required this.repository,
    required this.commit,
    required this.device,
    required this.files,
    this.author,
    this.license,
    this.licenseURI,
    this.noticeFiles = const <String>[],
  });

  final String id;
  final String source;

  /// .cfg path in its repository.
  final String path;
  final String repository;
  final String commit;

  /// "iphone" or "ipad" (layouts made for a tablet).
  final String device;

  /// Repository paths of the images the overlay uses.
  final List<String> files;
  final String? author;
  final String? license;
  final String? licenseURI;
  final List<String> noticeFiles;

  /// Immutable download link of a repository file at the pinned commit.
  Uri fileUri(String file) => Uri(
        scheme: 'https',
        host: 'raw.githubusercontent.com',
        pathSegments: <String>[...repository.split('/'), commit, ...file.split('/')],
      );

  String get webURL => 'https://github.com/$repository/blob/$commit/${path.split('/').map(Uri.encodeComponent).join('/')}';
}

/// The unified skin catalogs of one device: every source, deduplicated, and
/// the iPhone verdict of each entry for a console (central filter:
/// metadata first, then the native LibretroSkinCompatibility on the real
/// info.json, read with range requests, or on the converted overlay).
/// Verdicts are cached in `Caches/Libretro/skin-verdicts.json`; favorites
/// are kept in `Documents/Libretro/SkinFavorites.json`.
class LibretroSkinCatalogs {
  LibretroSkinCatalogs({
    required this.skins,
    required this.provenance,
    http.Client? client,
    Future<String> Function()? overlayIndex,
    Future<String> Function()? communitySkinsIndex,
    Future<List<BundledControllerSkin>> Function()? loadBundledSkins,
    Future<ByteData> Function(String)? loadAsset,
    Future<Map<String, dynamic>> Function(String directory)? inspect,
    DateTime Function()? clock,
    Future<Uint8List?> Function(String directory, String console, String orientation, double width, double height)? renderPreview,
    this.concurrency = 4,
    bool ownsClient = false,
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null || ownsClient,
        _overlayIndex = overlayIndex ?? readEffectiveOverlayIndex,
        _communitySkinsIndex = communitySkinsIndex ?? readEffectiveCommunitySkinsIndex,
        _loadAsset = loadAsset ?? rootBundle.load,
        _loadBundledSkins = loadBundledSkins ?? (() => BundledControllerSkin.load(loadAsset: loadAsset)),
        _inspect = inspect,
        _renderPreview = renderPreview,
        _clock = clock ?? DateTime.now;

  /// The catalogs installing into [skins], with their own HTTP client
  /// (closed by [dispose]).
  factory LibretroSkinCatalogs.over(LibretroSkinService skins) {
    final client = http.Client();
    return LibretroSkinCatalogs(
      skins: skins,
      provenance: LibretroSkinCatalogService(cacheDirectory: skins.cacheDirectory, skins: skins, client: client),
      client: client,
      ownsClient: true,
    );
  }

  static Future<LibretroSkinCatalogs> create() async => LibretroSkinCatalogs.over(await LibretroSkinService.create());

  static final _log = LoggerService.instance;

  static const String overlayIndexAsset = 'assets/data/libretro_skin_overlays.json';
  static const String overlayCatalogUrl =
      'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/assets/data/libretro_skin_overlays.json';
  static const int maxOverlayIndexBytes = 4 * 1024 * 1024;

  static const String communitySkinsAsset = 'assets/data/community_controller_skins.json';
  static const String communitySkinsCatalogUrl =
      'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/assets/data/community_controller_skins.json';
  static const int maxCommunitySkinsBytes = 8 * 1024 * 1024;

  static Future<File> cachedOverlayIndexFile() async {
    final support = await getApplicationSupportDirectory();
    return File(path.join(support.path, 'RewindBox', 'Catalogues', 'libretro_skin_overlays.json'));
  }

  static Future<File> cachedCommunitySkinsFile() async {
    final support = await getApplicationSupportDirectory();
    return File(path.join(support.path, 'RewindBox', 'Catalogues', 'community_controller_skins.json'));
  }

  /// Reads the cached OTA community skins catalogue when valid and non-empty, else the bundled asset.
  static Future<String> readEffectiveCommunitySkinsIndex({
    Future<File> Function()? cacheFile,
    Future<String> Function()? bundled,
  }) async {
    try {
      final file = await (cacheFile ?? cachedCommunitySkinsFile)();
      if (await file.exists()) {
        final length = await file.length();
        if (length > 0 && length <= maxCommunitySkinsBytes) {
          final body = await file.readAsString();
          if (parseCommunitySkinsIndex(body).isNotEmpty) return body;
        }
      }
    } catch (_) {
      // Missing plugin bindings in host tests or corrupt cache fall back cleanly to bundled JSON.
    }
    return (bundled ?? (() => rootBundle.loadString(communitySkinsAsset)))();
  }

  static ({String revision, int count})? _summarizeCommunitySkinsRaw(
    String raw,
  ) {
    final entries = _parseCommunitySkinsPure(raw);
    if (entries.isEmpty) return null;
    return (
      revision: sha256.convert(utf8.encode(raw)).toString(),
      count: entries.length,
    );
  }

  static ({String revision, int count})? _summarizeOverlayIndexRaw(String raw) {
    final entries = parseOverlayIndex(raw);
    if (entries.isEmpty) return null;
    return (
      revision: sha256.convert(utf8.encode(raw)).toString(),
      count: entries.length,
    );
  }

  static bool _validateCommunitySkinsBytes(Uint8List bytes) {
    final body = utf8.decode(bytes);
    return _parseCommunitySkinsPure(body).isNotEmpty;
  }

  static bool _validateOverlayIndexBytes(Uint8List bytes) {
    final body = utf8.decode(bytes);
    return parseOverlayIndex(body).isNotEmpty;
  }

  /// Content revision (SHA-256) and entry count of the active community skins catalogue.
  static Future<({String revision, int count})?> currentCommunitySkinsSummary({
    Future<File> Function()? cacheFile,
    Future<String> Function()? bundled,
  }) async {
    try {
      final file = await (cacheFile ?? cachedCommunitySkinsFile)();
      if (await file.exists()) {
        final length = await file.length();
        if (length > 0 && length <= maxCommunitySkinsBytes) {
          final body = await file.readAsString();
          final cachedSummary = await Isolate.run(
            () => _summarizeCommunitySkinsRaw(body),
          );
          if (cachedSummary != null) return cachedSummary;
        }
      }
    } catch (_) {
      // Missing plugin bindings in host tests or corrupt cache fall back cleanly to bundled JSON.
    }
    try {
      final raw =
          await (bundled ?? (() => rootBundle.loadString(communitySkinsAsset)))();
      return await Isolate.run(() => _summarizeCommunitySkinsRaw(raw));
    } catch (_) {
      return null;
    }
  }

  /// Validates and atomically stores an updated community skins catalogue JSON bytes payload.
  static Future<bool> applyPublishedCommunitySkinsIndex(
    Uint8List bytes, {
    Future<File> Function()? cacheFile,
  }) async {
    if (bytes.isEmpty || bytes.length > maxCommunitySkinsBytes) {
      throw const FormatException('Community skins index size out of range');
    }
    final valid = await Isolate.run(() => _validateCommunitySkinsBytes(bytes));
    if (!valid) {
      throw const FormatException('Community skins index is empty');
    }
    final file = await (cacheFile ?? cachedCommunitySkinsFile)();
    await file.parent.create(recursive: true);
    final partial = File('${file.path}.partial');
    await partial.writeAsBytes(bytes, flush: true);
    await partial.rename(file.path);
    return true;
  }

  /// Reads the cached OTA overlay catalogue when valid and non-empty, else the bundled asset.
  static Future<String> readEffectiveOverlayIndex({
    Future<File> Function()? cacheFile,
    Future<String> Function()? bundled,
  }) async {
    try {
      final file = await (cacheFile ?? cachedOverlayIndexFile)();
      if (await file.exists()) {
        final length = await file.length();
        if (length > 0 && length <= maxOverlayIndexBytes) {
          final body = await file.readAsString();
          if (parseOverlayIndex(body).isNotEmpty) return body;
        }
      }
    } catch (_) {
      // Missing plugin bindings in host tests or corrupt cache fall back cleanly to bundled JSON.
    }
    return (bundled ?? (() => rootBundle.loadString(overlayIndexAsset)))();
  }

  /// Content revision (SHA-256) and entry count of the active overlay catalogue.
  static Future<({String revision, int count})?> currentOverlayIndexSummary({
    Future<File> Function()? cacheFile,
    Future<String> Function()? bundled,
  }) async {
    try {
      final file = await (cacheFile ?? cachedOverlayIndexFile)();
      if (await file.exists()) {
        final length = await file.length();
        if (length > 0 && length <= maxOverlayIndexBytes) {
          final body = await file.readAsString();
          final cachedSummary = await Isolate.run(
            () => _summarizeOverlayIndexRaw(body),
          );
          if (cachedSummary != null) return cachedSummary;
        }
      }
    } catch (_) {
      // Missing plugin bindings in host tests or corrupt cache fall back cleanly to bundled JSON.
    }
    try {
      final raw =
          await (bundled ?? (() => rootBundle.loadString(overlayIndexAsset)))();
      return await Isolate.run(() => _summarizeOverlayIndexRaw(raw));
    } catch (_) {
      return null;
    }
  }

  /// Validates and atomically stores an updated overlay catalogue JSON bytes payload.
  static Future<bool> applyPublishedOverlayIndex(
    Uint8List bytes, {
    Future<File> Function()? cacheFile,
  }) async {
    if (bytes.isEmpty || bytes.length > maxOverlayIndexBytes) {
      throw const FormatException('Overlay index size out of range');
    }
    final valid = await Isolate.run(() => _validateOverlayIndexBytes(bytes));
    if (!valid) {
      throw const FormatException('Overlay index is empty');
    }
    final file = await (cacheFile ?? cachedOverlayIndexFile)();
    await file.parent.create(recursive: true);
    final partial = File('${file.path}.partial');
    await partial.writeAsBytes(bytes, flush: true);
    await partial.rename(file.path);
    return true;
  }
  static const String deltaSkinsRepository = 'delta-skins/delta-skins.github.io';
  static const List<String> deltaSkinsPages = <String>['gba', 'gbc', 'nds', 'n64', 'nes', 'snes', 'unofficial'];
  static const String verdictsFileName = 'skin-verdicts.json';
  static const String favoritesFileName = 'SkinFavorites.json';
  static const String inspectionFolderName = 'SkinInspection';

  /// Bump when the native or Dart rules change: cached verdicts are redone.
  static const int rulesVersion = 4;
  static const Duration verdictLifetime = Duration(days: 30);
  static const Duration unreachableLifetime = Duration(hours: 6);

  final LibretroSkinService skins;
  final LibretroSkinCatalogService provenance;
  final int concurrency;
  final http.Client _client;
  final bool _ownsClient;
  final Future<String> Function() _overlayIndex;
  final Future<String> Function() _communitySkinsIndex;
  final Future<ByteData> Function(String) _loadAsset;
  final Future<List<BundledControllerSkin>> Function() _loadBundledSkins;
  Future<List<LibretroCatalogSkin>>? _bundledEntries;
  final Future<Map<String, dynamic>> Function(String directory)? _inspect;
  final DateTime Function() _clock;
  final Future<Uint8List?> Function(String, String, String, double, double)? _renderPreview;
  final Map<String, Future<Map<String, Uint8List>>> _previews = {};
  final List<Future<void>> _previewWorkers = [Future<void>.value(), Future<void>.value()];
  int _nextPreviewWorker = 0;

  List<LibretroCatalogSkin>? _entries;
  final Set<String> _unavailable = <String>{};
  Map<String, Map<String, Object?>>? _verdicts;
  Set<String>? _favorites;
  bool _disposed = false;

  /// Sources that could not be read on the last [load] (labels shown).
  Set<String> get unavailableSources => Set<String>.unmodifiable(_unavailable);

  /// Available before any external request, including when entirely offline.
  Future<List<LibretroCatalogSkin>> bundledEntries() => _bundledEntries ??= _readBundledEntries();

  Future<List<LibretroCatalogSkin>> _readBundledEntries() async => List.unmodifiable([
    for (final bundle in await _loadBundledSkins()) LibretroCatalogSkin(
      key: 'bundled:${bundle.id}',
      source: LibretroSkinSources.rewindboxOriginals,
      name: bundle.name,
      consoles: [bundle.console],
      author: bundle.author,
      license: bundle.license,
      bundled: bundle,
    ),
  ]);

  /// Every catalog skin, deduplicated (the first source wins: Provenance,
  /// then the Delta Skins site, then the overlays). Null when no source
  /// could be read.
  Future<List<LibretroCatalogSkin>?> load({bool refresh = false}) async {
    if (_entries != null && !refresh) return _entries;
    _unavailable.clear();
    final merged = <String, LibretroCatalogSkin>{};
    var any = false;

    try {
      final originals = await bundledEntries();
      for (final entry in originals) { _mergeEntry(merged, entry); }
      any = originals.isNotEmpty;
    } catch (error) {
      _log.w('Bundled skin catalog unreadable: $error');
      _unavailable.add(LibretroSkinSources.rewindboxOriginals);
    }

    final provenanceEntries = await provenance.load(refresh: refresh);
    if (provenanceEntries == null) {
      _unavailable.add(LibretroSkinSources.provenance);
    } else {
      any = true;
      for (final entry in provenanceEntries) {
        // One unusable entry is skipped; it never takes the other catalog
        // entries and sources down with it (Build 446).
        final LibretroCatalogSkin skin;
        try {
          skin = fromProvenance(entry);
        } catch (error) {
          _log.w('Provenance skin skipped (${entry.downloadURL}): $error');
          continue;
        }
        _mergeEntry(merged, skin);
      }
    }
    try {
      for (final skin in await _deltaSkinsSite()) {
        _mergeEntry(merged, skin);
      }
      any = true;
    } catch (error) {
      _log.w('Delta Skins site unavailable: $error');
      _unavailable.add(LibretroSkinSources.deltaSkins);
    }
    try {
      final communityRaw = await _communitySkinsIndex();
      final communityEntries = await Isolate.run(
        () => _parseCommunitySkinsPure(communityRaw),
      );
      for (final skin in communityEntries) {
        _mergeEntry(merged, skin);
      }
      any = true;
    } catch (error) {
      _log.w('Community skin index unreadable: $error');
      _unavailable.add(LibretroSkinSources.communitySkins);
    }
    try {
      final overlayRaw = await _overlayIndex();
      final overlayEntries = await Isolate.run(
        () => parseOverlayIndex(overlayRaw),
      );
      for (final skin in overlayEntries) {
        _mergeEntry(merged, skin);
      }
      any = true;
    } catch (error) {
      _log.w('Overlay index unreadable: $error');
      _unavailable.addAll(LibretroSkinSources.overlaySources);
    }
    if (!any) return null;
    return _entries = _withoutDuplicateNames(merged.values.toList());
  }

  /// Entries listed for [console], most downloaded first.
  static List<LibretroCatalogSkin> forConsole(Iterable<LibretroCatalogSkin> entries, String console) =>
      entries.where((entry) => entry.isForConsole(console)).toList()
        ..sort((a, b) {
          if ((a.bundled != null) != (b.bundled != null)) return a.bundled != null ? -1 : 1;
          return (b.downloadCount ?? 0).compareTo(a.downloadCount ?? 0);
        });

  /// Case-insensitive search in names, authors and sources.
  static List<LibretroCatalogSkin> search(Iterable<LibretroCatalogSkin> entries, String query) {
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty) return entries.toList();
    return entries
        .where((entry) =>
            entry.name.toLowerCase().contains(needle) ||
            (entry.author?.toLowerCase().contains(needle) ?? false) ||
            <String>[entry.source, ...entry.catalogSources]
                .any((source) => LibretroSkinSources.label(source).toLowerCase().contains(needle)))
        .toList();
  }

  // ---- Sources ----

  static List<LibretroCatalogSkin> _parseCommunitySkinsPure(String text) {
    final rawEntries = LibretroSkinCatalogService.parse(text);
    final entries = <LibretroCatalogSkin>[];
    for (final entry in rawEntries) {
      try {
        entries.add(fromCommunity(entry));
      } catch (_) {
        // Skip malformed entry safely inside background isolate.
      }
    }
    return entries;
  }

  /// Entries of the bundled/OTA community controller skins index
  /// (`assets/data/community_controller_skins.json`).
  static List<LibretroCatalogSkin> parseCommunitySkinsIndex(String text) {
    final rawEntries = LibretroSkinCatalogService.parse(text);
    final entries = <LibretroCatalogSkin>[];
    for (final entry in rawEntries) {
      try {
        entries.add(fromCommunity(entry));
      } catch (error) {
        _log.w('Community skin skipped (${entry.downloadURL}): $error');
      }
    }
    return entries;
  }

  /// A community controller skin entry (Manic EMU, Skins4Delta, GitHub creator
  /// repositories), retaining its declared source, repository origin and license.
  static LibretroCatalogSkin fromCommunity(LibretroSkinCatalogEntry entry) {
    final normalized = normalizeDownloadURL(entry.downloadURL);
    final archiveEntry = entry.archiveEntry;
    final key = archiveEntry == null ? normalized : '$normalized#$archiveEntry';
    final declaredSource = (entry.source ?? '').trim();
    final source = LibretroSkinSources.all.contains(declaredSource)
        ? declaredSource
        : LibretroSkinSources.communitySkins;
    return LibretroCatalogSkin(
      key: key,
      source: source,
      name: entry.name,
      consoles: entry.consoles,
      author: entry.author,
      origin: entry.origin,
      thumbnailURL: entry.thumbnailURL,
      downloadCount: entry.downloadCount,
      license: entry.license,
      archive: entry,
      excludedReason: entry.isDirectDownload ? null : LibretroSkinCompatibility.notDirect,
    );
  }

  /// A Provenance catalog entry, attributed to the site or repository it
  /// lists (DeltaStyles, the Delta Skins site, creators' repositories).
  static LibretroCatalogSkin fromProvenance(LibretroSkinCatalogEntry entry) {
    final host = (entry.source ?? '').toLowerCase();
    final source = host.contains('deltastyles')
        ? LibretroSkinSources.deltaStyles
        : host.contains('delta-skins.github.io')
            ? LibretroSkinSources.deltaSkins
            : LibretroSkinSources.provenance;
    final normalized = normalizeDownloadURL(entry.downloadURL);
    final archiveEntry = entry.archiveEntry;
    return LibretroCatalogSkin(
      key: archiveEntry == null ? normalized : '$normalized#$archiveEntry',
      source: source,
      catalogSources: const <String>[LibretroSkinSources.provenance],
      name: entry.name,
      consoles: entry.consoles,
      author: entry.author,
      origin: source == LibretroSkinSources.provenance ? entry.source : null,
      thumbnailURL: entry.thumbnailURL,
      downloadCount: entry.downloadCount,
      license: entry.license,
      archive: entry,
      excludedReason: entry.isDirectDownload ? null : LibretroSkinCompatibility.notDirect,
    );
  }

  /// Same link whatever its spelling: `github.com/OWNER/REPO/raw/REF/PATH`
  /// and `raw.githubusercontent.com/OWNER/REPO/REF/PATH` agree, host case
  /// and percent-encoding are ignored.
  static String normalizeDownloadURL(String url) {
    final trimmed = url.trim();
    final uri = Uri.tryParse(trimmed.replaceAll(' ', '%20').replaceAll('#', '%23'));
    if (uri == null || uri.host.isEmpty) return trimmed.toLowerCase();
    // pathSegments are already percent-decoded. Decoding them a second time
    // threw on any non-ASCII character or literal '%': two published
    // DeltaStyles links ("pokÃ©mon pinball GBA", "DK control + real dpad Â")
    // made every catalog fail to load in Builds 444 and 445.
    List<String> segments;
    try {
      segments = uri.pathSegments.toList();
    } catch (_) {
      return trimmed.toLowerCase();
    }
    var host = uri.host.toLowerCase();
    if (host.startsWith('www.')) host = host.substring(4);
    if (host == 'github.com' && segments.length > 4 && (segments[2] == 'raw' || segments[2] == 'blob')) {
      host = 'raw.githubusercontent.com';
      segments = <String>[segments[0], segments[1], ...segments.sublist(3)];
    }
    final query = host == 'drive.google.com' ? '?${uri.query}' : '';
    return '$host/${segments.join('/')}$query';
  }

  Future<List<LibretroCatalogSkin>> _deltaSkinsSite() async {
    final entries = <LibretroCatalogSkin>[];
    for (final page in deltaSkinsPages) {
      final uri = Uri.https('raw.githubusercontent.com', '/$deltaSkinsRepository/master/$page.html');
      final response = await _client.get(uri).timeout(LibretroSkinCatalogService.requestTimeout);
      if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode} $uri');
      entries.addAll(parseDeltaSkinsPage(utf8.decode(response.bodyBytes, allowMalformed: true)));
    }
    return entries;
  }

  /// The skins of one Delta Skins site page: its `<img data-console
  /// data-maker data-supports data-download alt src>` cards.
  static List<LibretroCatalogSkin> parseDeltaSkinsPage(String html) {
    final entries = <LibretroCatalogSkin>[];
    for (final tag in RegExp(r'<img\b[^>]*\bdata-download\s*=[^>]*>', caseSensitive: false).allMatches(html)) {
      final card = _deltaSkinsCard(tag.group(0)!);
      if (card != null) entries.add(card);
    }
    return entries;
  }

  /// One card of a Delta Skins site page; null when it is unusable (a bad
  /// card is skipped, the rest of the page is kept).
  static LibretroCatalogSkin? _deltaSkinsCard(String text) {
    try {
      String? attribute(String name) {
        final match = RegExp('\\b$name\\s*=\\s*("([^"]*)"|\'([^\']*)\')', caseSensitive: false).firstMatch(text);
        final value = match?.group(2) ?? match?.group(3);
        return value == null || value.trim().isEmpty ? null : _unescape(value.trim());
      }

      final download = attribute('data-download');
      final name = attribute('alt');
      final console = attribute('data-console');
      if (download == null || name == null || console == null) return null;
      final consoles = _deltaSkinsConsoles(console, name);
      if (consoles.isEmpty) return null;
      final source = attribute('src');
      final thumbnail = source == null
          ? null
          : 'https://raw.githubusercontent.com/$deltaSkinsRepository/master/${source.split('/').map(Uri.encodeComponent).join('/')}';
      final archive = LibretroSkinCatalogEntry(
        id: 'ds-${normalizeDownloadURL(download).hashCode.toUnsigned(32).toRadixString(16)}',
        name: name,
        author: attribute('data-maker'),
        systems: consoles,
        downloadURL: download,
        thumbnailURL: thumbnail,
        source: 'delta-skins.github.io',
      );
      return LibretroCatalogSkin(
        key: normalizeDownloadURL(download),
        source: LibretroSkinSources.deltaSkins,
        name: name,
        consoles: consoles,
        author: archive.author,
        thumbnailURL: thumbnail,
        archive: archive,
        supports: attribute('data-supports'),
        excludedReason: archive.isDirectDownload ? null : LibretroSkinCompatibility.notDirect,
      );
    } catch (error) {
      _log.w('Delta Skins card skipped: $error');
      return null;
    }
  }

  static List<String> _deltaSkinsConsoles(String page, String name) {
    switch (page.toLowerCase()) {
      case 'gba':
        return const <String>['gba'];
      case 'gbc':
        return const <String>['gb', 'gbc'];
      case 'nds':
        return const <String>['nds'];
      case 'n64':
        return const <String>['n64'];
      case 'nes':
        return const <String>['nes'];
      case 'snes':
        return const <String>['snes'];
    }
    // "unofficial": systems Delta itself does not run, named in the title.
    final lower = name.toLowerCase();
    if (lower.contains('game gear')) return const <String>['gg'];
    if (lower.contains('sms') || lower.contains('master system')) return const <String>['sms'];
    if (lower.contains('sg-1000') || lower.contains('sg1000')) return const <String>['sg1000'];
    if (lower.contains('genesis') || lower.contains('mega drive')) return const <String>['md', 'mcd', '32x'];
    if (lower.contains('psp')) return const <String>['psp'];
    if (lower.contains('ps1') || lower.contains('psx') || lower.contains('playstation')) return const <String>['psx'];
    return const <String>[];
  }

  static String _unescape(String value) => value
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>');

  /// Entries of the bundled overlay index.
  static List<LibretroCatalogSkin> parseOverlayIndex(String text) {
    final json = jsonDecode(text);
    if (json is! Map || json['entries'] is! List) throw const FormatException('overlay index without entries');
    final sources = json['sources'] is Map ? json['sources'] as Map : const <Object?, Object?>{};
    final entries = <LibretroCatalogSkin>[];
    for (final raw in json['entries'] as List) {
      if (raw is! Map) continue;
      final source = raw['source'];
      final cfgPath = raw['path'];
      final id = raw['id'];
      final description = sources[source];
      if (source is! String || cfgPath is! String || id is! String || description is! Map) continue;
      final repository = description['repository'];
      final commit = description['commit'];
      if (repository is! String || commit is! String) continue;
      final excluded = raw['excluded'];
      final files = raw['files'];
      entries.add(LibretroCatalogSkin(
        key: 'overlay:$source:$cfgPath',
        source: source,
        name: raw['name'] is String ? raw['name'] as String : path.basenameWithoutExtension(cfgPath),
        consoles: <String>[for (final console in (raw['consoles'] as List? ?? const <Object?>[])) if (console is String) console],
        author: raw['author'] is String ? raw['author'] as String : (description['author'] is String ? description['author'] as String : null),
        origin: repository,
        license: description['license'] is String ? description['license'] as String : null,
        overlay: LibretroOverlayEntry(
          id: id,
          source: source,
          path: cfgPath,
          repository: repository,
          commit: commit,
          device: raw['device'] == 'ipad' ? 'ipad' : 'iphone',
          author: raw['author'] is String ? raw['author'] as String : (description['author'] is String ? description['author'] as String : null),
          license: description['license'] is String ? description['license'] as String : null,
          licenseURI: description['license_uri'] is String ? description['license_uri'] as String : null,
          noticeFiles: <String>[for (final file in (raw['notice_files'] is List ? raw['notice_files'] as List : const <Object?>[])) if (file is String) file],
          files: <String>[for (final file in (files is List ? files : const <Object?>[])) if (file is String) file],
        ),
        excludedReason: excluded is String ? excluded : null,
      ));
    }
    return entries;
  }

  static String _canonicalSkinName(String raw) {
    var value = raw.trim().toLowerCase();
    const replacements = <String, String>{
      'é': 'e', 'è': 'e', 'ê': 'e', 'ë': 'e',
      'à': 'a', 'â': 'a', 'ä': 'a', 'á': 'a', 'ã': 'a',
      'î': 'i', 'ï': 'i', 'í': 'i', 'ì': 'i',
      'ô': 'o', 'ö': 'o', 'ó': 'o', 'ò': 'o', 'õ': 'o',
      'ù': 'u', 'û': 'u', 'ü': 'u', 'ú': 'u',
      'ç': 'c', 'ñ': 'n', 'ý': 'y', 'ÿ': 'y',
    };
    replacements.forEach((from, to) => value = value.replaceAll(from, to));
    value = value.replaceAll(RegExp(r'\s*\(\d+\)\s*$'), '');
    value = value.replaceAll(RegExp(r'\s+copy(?:\s+\d+)?\s*$'), '');
    value = value.replaceAll(RegExp(r'[_.\-/\\]+'), ' ');
    value = value.replaceAll(RegExp(r'[^\p{L}\p{N}\s]+', unicode: true), ' ');
    return value.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String _canonicalAuthor(String? raw) {
    if (raw == null) return '';
    return raw.trim().toLowerCase().replaceFirst(RegExp(r'^@+'), '').replaceAll(RegExp(r'\s+'), ' ');
  }

  static int _compareSkins(LibretroCatalogSkin a, LibretroCatalogSkin b) {
    final aBundled = a.bundled != null ? 1 : 0;
    final bBundled = b.bundled != null ? 1 : 0;
    if (aBundled != bBundled) return aBundled.compareTo(bBundled);
    final dlCmp = (a.downloadCount ?? 0).compareTo(b.downloadCount ?? 0);
    if (dlCmp != 0) return dlCmp;
    final aAuthor = (a.author ?? '').trim().isNotEmpty ? 1 : 0;
    final bAuthor = (b.author ?? '').trim().isNotEmpty ? 1 : 0;
    if (aAuthor != bAuthor) return aAuthor.compareTo(bAuthor);
    final aLicense = (a.license ?? '').trim().isNotEmpty ? 1 : 0;
    final bLicense = (b.license ?? '').trim().isNotEmpty ? 1 : 0;
    if (aLicense != bLicense) return aLicense.compareTo(bLicense);
    final aThumb = (a.thumbnailURL ?? '').trim().isNotEmpty ? 1 : 0;
    final bThumb = (b.thumbnailURL ?? '').trim().isNotEmpty ? 1 : 0;
    return aThumb.compareTo(bThumb);
  }

  static LibretroCatalogSkin _mergeSkinMetadata(
    LibretroCatalogSkin primary,
    LibretroCatalogSkin secondary,
  ) {
    final sources = <String>{
      primary.source,
      ...primary.catalogSources,
      secondary.source,
      ...secondary.catalogSources,
    }.toList();
    String? pickText(String? a, String? b) => (a != null && a.trim().isNotEmpty) ? a : (b != null && b.trim().isNotEmpty ? b : null);
    return LibretroCatalogSkin(
      key: primary.key,
      source: primary.source,
      name: primary.name,
      consoles: primary.consoles,
      author: pickText(primary.author, secondary.author),
      origin: pickText(primary.origin, secondary.origin),
      thumbnailURL: pickText(primary.thumbnailURL, secondary.thumbnailURL),
      downloadCount: (primary.downloadCount ?? 0) >= (secondary.downloadCount ?? 0)
          ? primary.downloadCount ?? secondary.downloadCount
          : secondary.downloadCount,
      license: pickText(primary.license, secondary.license),
      archive: primary.archive ?? secondary.archive,
      overlay: primary.overlay ?? secondary.overlay,
      excludedReason: primary.excludedReason ?? secondary.excludedReason,
      supports: pickText(primary.supports, secondary.supports),
      bundled: primary.bundled ?? secondary.bundled,
      catalogSources: sources,
    );
  }

  /// Public deduplication helper for unit tests and catalog merging.
  static List<LibretroCatalogSkin> deduplicateEntries(List<LibretroCatalogSkin> entries) =>
      _withoutDuplicateNames(entries);

  /// Hides a skin published twice under the same canonical name (ignoring
  /// accents, separators, case and copy suffixes) for the same consoles,
  /// merging authorless matches and keeping the richest metadata + all sources.
  static List<LibretroCatalogSkin> _withoutDuplicateNames(List<LibretroCatalogSkin> entries) {
    final kept = <String, LibretroCatalogSkin>{};
    final byNameConsole = <String, String>{};
    final authoredByNameConsole = <String, String>{};
    for (final entry in entries) {
      final consoles = <String>[...entry.consoles]..sort();
      final canonicalName = _canonicalSkinName(entry.name);
      final canonicalAuthor = _canonicalAuthor(entry.author);
      final nameKey = '$canonicalName|${consoles.join(',')}';
      var identity = '$canonicalName|$canonicalAuthor|${consoles.join(',')}';

      String? targetKey;
      if (kept.containsKey(identity)) {
        targetKey = identity;
      } else if (canonicalAuthor.isEmpty && authoredByNameConsole.containsKey(nameKey)) {
        // Authorless duplicate matches an existing authored entry for the same consoles.
        targetKey = authoredByNameConsole[nameKey];
      } else if (canonicalAuthor.isNotEmpty) {
        final existingNoAuthor = '$canonicalName||${consoles.join(',')}';
        if (kept.containsKey(existingNoAuthor)) {
          // Promote the authored key and merge the earlier authorless entry.
          final earlier = kept.remove(existingNoAuthor)!;
          final pick = _compareSkins(entry, earlier) >= 0
              ? _mergeSkinMetadata(entry, earlier)
              : _mergeSkinMetadata(earlier, entry);
          kept[identity] = pick;
          byNameConsole[nameKey] = identity;
          authoredByNameConsole[nameKey] = identity;
          continue;
        }
      }

      if (targetKey == null) {
        kept[identity] = entry;
        byNameConsole.putIfAbsent(nameKey, () => identity);
        if (canonicalAuthor.isNotEmpty) authoredByNameConsole[nameKey] = identity;
      } else {
        final previous = kept[targetKey]!;
        final merged = _compareSkins(entry, previous) > 0
            ? _mergeSkinMetadata(entry, previous)
            : _mergeSkinMetadata(previous, entry);
        kept[targetKey] = merged;
      }
    }
    return kept.values.toList();
  }

  static void _mergeEntry(Map<String, LibretroCatalogSkin> entries, LibretroCatalogSkin entry) {
    final previous = entries[entry.key];
    entries[entry.key] = previous == null ? entry : previous.withCatalogSources(<String>[
      ...previous.catalogSources, entry.source, ...entry.catalogSources,
    ]);
  }

  // ---- Central filter ----

  File get _verdictsFile => File(path.join(skins.cacheDirectory, verdictsFileName));

  Future<Map<String, Map<String, Object?>>> _loadVerdicts() async {
    final loaded = _verdicts;
    if (loaded != null) return loaded;
    final verdicts = <String, Map<String, Object?>>{};
    try {
      final file = _verdictsFile;
      if (await file.exists()) {
        final json = jsonDecode(await file.readAsString());
        if (json is Map && json['rules'] == rulesVersion && json['entries'] is Map) {
          (json['entries'] as Map).forEach((key, value) {
            if (key is String && value is Map) verdicts[key] = Map<String, Object?>.from(value);
          });
        }
      }
    } catch (error) {
      _log.w('Skin verdict cache unreadable: $error');
    }
    return _verdicts = verdicts;
  }

  Future<void> _saveVerdicts() async {
    final verdicts = _verdicts;
    if (verdicts == null) return;
    try {
      final file = _verdictsFile;
      await file.parent.create(recursive: true);
      final partial = File('${file.path}.part');
      await partial.writeAsString(jsonEncode(<String, Object?>{'rules': rulesVersion, 'entries': verdicts}), flush: true);
      await partial.rename(file.path);
    } catch (error) {
      _log.w('Skin verdict cache not written: $error');
    }
  }

  static String _verdictKey(LibretroCatalogSkin entry, String console) =>
      '${entry.key}|$console${entry.bundled == null ? '' : '|${entry.bundled!.sha256}'}';

  /// The verdict known without any network access: a reason from the
  /// catalog data, or a fresh cached analysis; null when [classify] must run.
  Future<LibretroSkinCompatibility?> knownVerdict(LibretroCatalogSkin entry, String console) async {
    final excluded = _staticExclusion(entry, console);
    if (excluded != null) return excluded;
    final cached = (await _loadVerdicts())[_verdictKey(entry, console)];
    if (cached == null) return null;
    final checked = DateTime.tryParse('${cached['checkedAt']}');
    final verdict = LibretroSkinCompatibility.fromJson(cached['verdict'], console: console);
    if (checked == null || verdict == null) return null;
    final unreachable = verdict.reasons.contains(LibretroSkinCompatibility.unreachable);
    final lifetime = unreachable ? unreachableLifetime : verdictLifetime;
    if (_clock().difference(checked) > lifetime) return null;
    return verdict;
  }

  static LibretroSkinCompatibility? _staticExclusion(LibretroCatalogSkin entry, String console) {
    if (entry.bundled != null && entry.bundled!.console != console) {
      return LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.otherConsole);
    }
    final reason = entry.excludedReason;
    if (reason != null) return LibretroSkinCompatibility.excluded(console, reason);
    if (!DolphinSkins.skinConsoles.containsKey(console)) {
      return LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.system);
    }
    // RetroArch overlays drive the libretro renderer only; Dolphin reads
    // Delta and Manic skins (docs/dolphin-skins.md).
    if (entry.overlay != null && DolphinSkins.isDolphinConsole(console)) {
      return LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.overlayUnsupported);
    }
    return null;
  }

  /// Verdicts of [entries] for [console]: known ones at once, the others
  /// analysed [concurrency] at a time, most downloaded first. [onVerdict]
  /// reports each one as it arrives.
  Future<Map<String, LibretroSkinCompatibility>> classifyAll(
    List<LibretroCatalogSkin> entries,
    String console, {
    void Function(LibretroCatalogSkin entry, LibretroSkinCompatibility verdict)? onVerdict,
    bool Function()? cancelled,
  }) async {
    final verdicts = <String, LibretroSkinCompatibility>{};
    final pending = <LibretroCatalogSkin>[];
    for (final entry in entries) {
      final known = await knownVerdict(entry, console);
      if (known == null) {
        pending.add(entry);
      } else {
        verdicts[entry.key] = known;
        onVerdict?.call(entry, known);
      }
    }
    pending.sort((a, b) => (b.downloadCount ?? 0).compareTo(a.downloadCount ?? 0));
    var unsaved = 0;
    await runBounded<LibretroCatalogSkin>(pending, concurrency, (entry) async {
      if (cancelled?.call() ?? false) return;
      final verdict = await classify(entry, console, save: false);
      verdicts[entry.key] = verdict;
      onVerdict?.call(entry, verdict);
      if (++unsaved >= 20) {
        unsaved = 0;
        await _saveVerdicts();
      }
    }, label: 'Skin compatibility');
    await _saveVerdicts();
    return verdicts;
  }

  /// The iPhone verdict of one entry for [console] (cached).
  Future<LibretroSkinCompatibility> classify(LibretroCatalogSkin entry, String console, {bool save = true}) async {
    final known = await knownVerdict(entry, console);
    if (known != null) return known;
    LibretroSkinCompatibility verdict;
    final inspection = Directory(path.join(skins.cacheDirectory, inspectionFolderName, _randomName()));
    try {
      if (entry.bundled != null) {
        verdict = await _classifyBundled(entry.bundled!, console);
      } else if (entry.overlay != null) {
        verdict = await _classifyOverlay(entry.overlay!, console, inspection);
      } else {
        verdict = await _classifyArchive(entry, console, inspection);
      }
    } on LibretroRemoteSkinInspectionException catch (error) {
      _log.w('Skin ${entry.key} not analysed: $error');
      verdict = LibretroSkinCompatibility.excluded(
        console,
        error.network ? LibretroSkinCompatibility.unreachable : LibretroSkinCompatibility.invalid,
      );
    } catch (error) {
      _log.w('Skin ${entry.key} not analysed: $error');
      verdict = LibretroSkinCompatibility.excluded(console,
        entry.bundled != null ? LibretroSkinCompatibility.invalid : LibretroSkinCompatibility.unreachable);
    } finally {
      try {
        if (await inspection.exists()) await inspection.delete(recursive: true);
      } catch (_) {}
    }
    // Requests cut by dispose() say nothing about the file: not recorded.
    if (_disposed) return verdict;
    (await _loadVerdicts())[_verdictKey(entry, console)] = <String, Object?>{
      'checkedAt': _clock().toUtc().toIso8601String(),
      'verdict': verdict.toJson(),
    };
    if (save) await _saveVerdicts();
    return verdict;
  }

  Future<LibretroSkinCompatibility> _classifyArchive(
    LibretroCatalogSkin entry,
    String console,
    Directory inspection,
  ) async {
    final uri = entry.archive?.downloadUri;
    if (uri == null) return LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.notDirect);
    final archive = await LibretroRemoteSkinInspector(client: _client).read(
      uri,
      archiveEntry: entry.archive?.archiveEntry,
    );
    await LibretroRemoteSkinInspector.materialize(archive, inspection);
    return _nativeVerdict(inspection, console);
  }

  Future<Uint8List> _bundledBytes(BundledControllerSkin bundle) async {
    final data = await _loadAsset(bundle.archiveAsset);
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    if (bytes.length != bundle.size || bytes.length > LibretroSkinService.maxArchiveBytes ||
        sha256.convert(bytes).toString() != bundle.sha256) {
      throw const FormatException('Bundled skin size or SHA-256 mismatch');
    }
    return bytes;
  }

  Future<LibretroSkinCompatibility> _classifyBundled(BundledControllerSkin bundle, String console) async {
    final archive = LibretroRemoteSkinInspector(client: _client).readBytes(await _bundledBytes(bundle));
    final decoded = jsonDecode(utf8.decode(archive.infoJson));
    final report = decoded is Map ? DolphinSkins.inspect(Map<String, dynamic>.from(decoded),
      archive.entries.toSet()) : null;
    if (report == null) return LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.invalid);
    if (report.console != console) return LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.otherConsole);
    return report.compatibility;
  }

  Future<LibretroSkinCompatibility> _classifyOverlay(
    LibretroOverlayEntry overlay,
    String console,
    Directory inspection,
  ) async {
    final conversion = await _convert(overlay, console);
    if (!conversion.converted) {
      return LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.overlayUnsupported);
    }
    await inspection.create(recursive: true);
    await File(path.join(inspection.path, 'info.json')).writeAsString(jsonEncode(conversion.info));
    for (final file in conversion.files.keys) {
      final stub = LibretroRemoteSkinInspector.stubFor(file);
      if (stub == null) continue;
      final target = File(path.join(inspection.path, file));
      await target.parent.create(recursive: true);
      await target.writeAsBytes(stub);
    }
    return _nativeVerdict(inspection, console);
  }

  Future<LibretroOverlayConversion> _convert(LibretroOverlayEntry overlay, String console) async {
    final bytes = await _readOverlayFile(overlay, overlay.path, 1024 * 1024);
    final conversion = LibretroOverlayConverter.convert(
      utf8.decode(bytes),
      cfgPath: overlay.path,
      console: console,
      name: path.basenameWithoutExtension(overlay.path).replaceAll('_', ' '),
      identifier: 'org.neostation.overlay.${overlay.id}.$console',
      device: overlay.device,
    );
    // Do not silently remove an image while leaving its reference in info.json.
    for (final file in conversion.files.values) {
      if (!overlay.files.contains(file)) conversion.problems.add('missing indexed resource: $file');
    }
    conversion.info['author'] = overlay.author;
    conversion.info['sourceAttribution'] = <String, Object?>{
      'url': overlay.webURL, 'revision': overlay.commit, 'author': overlay.author,
      'license': overlay.license, 'licenseURI': overlay.licenseURI,
      'modifications': 'Layout converted for RewindBox; selected images packaged. Original CFG and notices retained in source/.',
    };
    return LibretroOverlayConversion(info: conversion.info, files: conversion.files,
      problems: conversion.problems, droppedCommands: conversion.droppedCommands,
      orientations: conversion.orientations, sourceFiles: <String, List<int>>{'source/original.cfg': bytes});
  }

  Future<LibretroSkinCompatibility> _nativeVerdict(Directory inspection, String console) async {
    // GameCube and Wii skins are read by the Dart reader (docs/dolphin-skins.md).
    if (DolphinSkins.isDolphinConsole(console) && _inspect == null) {
      final report = await DolphinSkins.inspectDirectory(inspection.path);
      if (report == null) return LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.invalid);
      if (report.console != console) {
        return LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.otherConsole);
      }
      return report.compatibility;
    }
    final inspect = _inspect ??
        (String directory) => LibretroInternalBridge.inspectSkin(directory: directory, consoleGeometry: skins.consoleGeometry);
    final inspected = await inspect(inspection.path);
    if (inspected['ok'] != true) {
      return LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.invalid);
    }
    final rawSummary = inspected['summary'];
    final summary = rawSummary is Map ? rawSummary : const <Object?, Object?>{};
    final verdict = LibretroSkinCompatibility.fromSummary(summary['compatibility'])[console];
    if (verdict != null) return verdict;
    // The native filter reports every console the skin declares: a console
    // without a report is one the skin's info.json does not name.
    final consoles = summary['consoles'];
    final declared = consoles is List && consoles.contains(console);
    return LibretroSkinCompatibility.excluded(
      console,
      declared ? LibretroSkinCompatibility.invalid : LibretroSkinCompatibility.otherConsole,
    );
  }

  /// Hidden from the catalogs of [console]: refused by the central filter,
  /// except a check that could not reach the file (shown, the install
  /// re-checks it). On an iPad ([tablet]) only the refusals that do not
  /// depend on the iPhone's screen hide an entry.
  static bool hidden(LibretroSkinCompatibility? verdict, {bool tablet = false}) {
    if (verdict == null || verdict.offered) return false;
    if (verdict.reasons.contains(LibretroSkinCompatibility.unreachable)) return false;
    if (!tablet) return true;
    return verdict.reasons.any(LibretroSkinCompatibility.deviceIndependentReasons.contains);
  }

  // ---- Favorites ----

  File get _favoritesFile => File(path.join(path.dirname(skins.skinsDirectory), favoritesFileName));

  Future<Set<String>> favorites() async {
    final loaded = _favorites;
    if (loaded != null) return loaded;
    final favorites = <String>{};
    try {
      final file = _favoritesFile;
      if (await file.exists()) {
        final json = jsonDecode(await file.readAsString());
        if (json is List) favorites.addAll(json.whereType<String>());
      }
    } catch (error) {
      _log.w('Skin favorites unreadable: $error');
    }
    return _favorites = favorites;
  }

  Future<void> setFavorite(LibretroCatalogSkin entry, bool favorite) async {
    final favorites = await this.favorites();
    if (favorite ? !favorites.add(entry.key) : !favorites.remove(entry.key)) return;
    try {
      final file = _favoritesFile;
      await file.parent.create(recursive: true);
      final partial = File('${file.path}.part');
      await partial.writeAsString(jsonEncode(favorites.toList()..sort()), flush: true);
      await partial.rename(file.path);
    } catch (error) {
      _log.w('Skin favorites not written: $error');
    }
  }

  // ---- Installation ----

  /// Downloads and installs an entry for [console] through the same import
  /// as Files (limits, native parser, iPhone filter, replacement).
  Future<LibretroSkinImportResult> install(LibretroCatalogSkin entry, String console) async {
    final bundled = entry.bundled;
    if (bundled != null) return _installBundled(bundled, console);
    final archive = entry.archive;
    if (archive != null) return provenance.download(archive, targetConsole: console);
    final overlay = entry.overlay;
    if (overlay == null) return const LibretroSkinImportFailed(LibretroSkinMessages.importFailed);
    final folder = Directory(path.join(skins.cacheDirectory, LibretroSkinCatalogService.downloadsFolderName));
    final zip = File(path.join(folder.path, '${_randomName()}.zip'));
    try {
      final conversion = await _convert(overlay, console);
      if (!conversion.converted) {
        return LibretroSkinImportFailed(
          LibretroSkinMessages.notPlayable,
          technicalDetails: conversion.problems.join('; '),
          compatibility: <LibretroSkinCompatibility>[
            LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.overlayUnsupported),
          ],
        );
      }
      final bundle = Archive();
      final info = utf8.encode(jsonEncode(conversion.info));
      bundle.addFile(ArchiveFile('info.json', info.length, info));
      var total = info.length + conversion.sourceFiles.values.fold<int>(0, (n, bytes) => n + bytes.length);
      final sourceFiles = <String, List<int>>{...conversion.sourceFiles};
      for (var i = 0; i < overlay.noticeFiles.length; i++) {
        final file = overlay.noticeFiles[i];
        sourceFiles['source/notices/$i-${path.posix.basename(file)}'] = await _readOverlayFile(
          overlay, file, min(1024 * 1024, LibretroSkinService.maxArchiveBytes - total));
        total += sourceFiles['source/notices/$i-${path.posix.basename(file)}']!.length;
      }
      for (final file in sourceFiles.entries) {
        bundle.addFile(ArchiveFile(file.key, file.value.length, file.value));
      }
      for (final file in conversion.files.entries) {
        final bytes = await _readOverlayFile(overlay, file.value,
            min(16 * 1024 * 1024, LibretroSkinService.maxArchiveBytes - total));
        total += bytes.length;
        bundle.addFile(ArchiveFile(file.key, bytes.length, bytes));
      }
      await folder.create(recursive: true);
      await zip.writeAsBytes(ZipEncoder().encode(bundle), flush: true);
      return await skins.importFromFile(
        zip.path,
        source: overlay.webURL,
        author: overlay.author ?? entry.author,
        license: entry.license,
        targetConsole: console,
      );
    } on LibretroRemoteSkinInspectionException catch (error) {
      return LibretroSkinImportFailed(LibretroSkinMessages.download, technicalDetails: '$error');
    } on FormatException catch (error) {
      return LibretroSkinImportFailed(LibretroSkinMessages.importFailed, technicalDetails: '$error');
    } on TimeoutException catch (error) {
      return LibretroSkinImportFailed(LibretroSkinMessages.download, technicalDetails: '$error');
    } on IOException catch (error) {
      return LibretroSkinImportFailed(LibretroSkinMessages.download, technicalDetails: '$error');
    } on http.ClientException catch (error) {
      return LibretroSkinImportFailed(LibretroSkinMessages.download, technicalDetails: '$error');
    } finally {
      try {
        if (await zip.exists()) await zip.delete();
      } catch (_) {}
    }
  }

  Future<LibretroSkinImportResult> _installBundled(BundledControllerSkin bundle, String console) async {
    if (bundle.console != console) {
      return LibretroSkinImportFailed(LibretroSkinMessages.notPlayable,
        compatibility: [LibretroSkinCompatibility.excluded(console, LibretroSkinCompatibility.otherConsole)]);
    }
    final directory = Directory(path.join(skins.cacheDirectory, LibretroSkinCatalogService.downloadsFolderName));
    final file = File(path.join(directory.path, '${_randomName()}.manicskin'));
    try {
      final bytes = await _bundledBytes(bundle);
      await directory.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
      return await skins.importFromFile(file.path, source: 'RewindBox Originals',
        author: bundle.author, license: bundle.license, targetConsole: console);
    } catch (error) {
      return LibretroSkinImportFailed(LibretroSkinMessages.importFailed, technicalDetails: '$error');
    } finally {
      try { if (await file.exists()) await file.delete(); } catch (_) {}
    }
  }

  /// Identifier prefix of RewindBox's own bundled packs (their info.json).
  static const String rewindboxIdentifierPrefix = 'org.rewindbox.';

  /// One refresh at a time per skins folder (app start and the skin page may
  /// both ask): a second caller waits for the running one.
  static final Map<String, Future<List<LibretroInstalledSkin>>> _refreshing = {};

  /// [refreshInstalledBundledSkins] for [skins] with catalogs of its own
  /// (disposed afterwards). Never throws.
  static Future<List<LibretroInstalledSkin>> refreshBundledSkins(LibretroSkinService skins) async {
    final catalogs = LibretroSkinCatalogs.over(skins);
    try {
      return await catalogs.refreshInstalledBundledSkins();
    } finally {
      catalogs.dispose();
    }
  }

  /// RewindBox's own bundled packs follow the archive this build ships.
  ///
  /// A bundled pack is copied into `Skins/<id>` when it is installed, and an
  /// app update never touches that copy: a GameCube Pocket — Original
  /// installed by IPA 643 kept drawing its old opaque sprites and off-centre
  /// caps after IPA 650 shipped the corrected archive under the same
  /// identifier. Here an installed skin whose identifier is a bundled pack's
  /// (`org.rewindbox.*`, read from the shipped archive) and whose archive
  /// SHA-256 is not the shipped one is replaced by the shipped archive through
  /// [LibretroSkinService.replace]: the new copy is installed first, every
  /// console and game selection naming the old copy moves to it, then the old
  /// copy is deleted; on any failure the old copy keeps its files and
  /// selections. Nothing is installed that was not installed before, and a skin
  /// of any other identifier is never touched. The common case (nothing stale)
  /// only compares the recorded SHA-256 with the catalog: no archive is read.
  /// Returns the refreshed skins.
  Future<List<LibretroInstalledSkin>> refreshInstalledBundledSkins() {
    final key = skins.skinsDirectory;
    // A block body: an arrow returning the removed future (this very one)
    // would make whenComplete wait for itself.
    return _refreshing[key] ??= _refreshInstalledBundledSkins().whenComplete(() {
      _refreshing.remove(key);
    });
  }

  Future<List<LibretroInstalledSkin>> _refreshInstalledBundledSkins() async {
    final refreshed = <LibretroInstalledSkin>[];
    try {
      final bundles = await _loadBundledSkins();
      final shipped = {for (final bundle in bundles) bundle.sha256};
      final stale = [
        for (final skin in await skins.installedSkins())
          if (skin.identifier.startsWith(rewindboxIdentifierPrefix) && !shipped.contains(skin.sha256)) skin,
      ];
      if (stale.isEmpty) return refreshed;
      for (final bundle in bundles) {
        final candidates = [for (final skin in stale) if (skin.consoles.contains(bundle.console)) skin];
        if (candidates.isEmpty) continue;
        try {
          final archive = LibretroRemoteSkinInspector(client: _client).readBytes(await _bundledBytes(bundle));
          final decoded = jsonDecode(utf8.decode(archive.infoJson));
          final identifier = decoded is Map ? decoded['identifier'] : null;
          if (identifier is! String || !identifier.startsWith(rewindboxIdentifierPrefix)) continue;
          if (!candidates.any((skin) => skin.identifier == identifier)) continue;
          final result = await _installBundled(bundle, bundle.console);
          if (result is LibretroSkinNeedsReplaceConfirmation) {
            if (result.existing.identifier != identifier || shipped.contains(result.existing.sha256)) {
              await skins.discard(result);
              continue;
            }
            final replaced = await skins.replace(result);
            if (replaced is LibretroSkinImported) {
              refreshed.add(replaced.skin);
              _log.i('Bundled skin ${bundle.id} refreshed: ${result.existing.id} -> ${replaced.skin.id}');
            } else {
              _log.w('Bundled skin ${bundle.id} not refreshed: $replaced');
            }
          } else if (result is LibretroSkinImportFailed) {
            _log.w('Bundled skin ${bundle.id} not refreshed: ${result.messageKey} ${result.technicalDetails}');
          }
        } catch (error) {
          _log.w('Bundled skin ${bundle.id} not refreshed: $error');
        }
      }
    } catch (error) {
      _log.w('Bundled skin refresh skipped: $error');
    }
    return refreshed;
  }

  /// The same converted layout and native compositor used by gameplay. Never
  /// substitute an individual descriptor image for a complete controller.
  /// At most two compositions/downloads run together; pinned PNGs work offline.
  Future<Map<String, Uint8List>> overlayPreviews(LibretroOverlayEntry overlay, String console) {
    final key = sha256.convert(utf8.encode(jsonEncode([
      rulesVersion, overlay.repository, overlay.commit, overlay.path, overlay.device,
      console, skins.consoleGeometry,
    ]))).toString();
    final existing = _previews[key];
    if (existing != null) return existing;
    // The disk cache remains authoritative when scrolling back through a large catalog.
    if (_previews.length >= 32) _previews.remove(_previews.keys.first);
    final worker = _nextPreviewWorker++ % _previewWorkers.length;
    final future = _previewWorkers[worker].then((_) => _composeOverlay(overlay, console, key));
    _previewWorkers[worker] = future.then<void>((_) {});
    return _previews[key] = future;
  }

  Future<Uint8List> _readOverlayFile(LibretroOverlayEntry overlay, String file, int limit) async {
    if (_disposed || limit <= 0) throw const LibretroRemoteSkinInspectionException('download cancelled or too large');
    final response = await _client.send(http.Request('GET', overlay.fileUri(file)))
        .timeout(LibretroSkinCatalogService.requestTimeout);
    if (response.statusCode != 200 || (response.contentLength ?? 0) > limit) {
      await response.stream.listen((_) {}).cancel();
      throw LibretroRemoteSkinInspectionException('HTTP ${response.statusCode} or oversized resource: $file', network: true);
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream.timeout(LibretroSkinCatalogService.requestTimeout)) {
      if (_disposed || bytes.length + chunk.length > limit) {
        throw const LibretroRemoteSkinInspectionException('resource exceeds download limit');
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  Future<Map<String, Uint8List>> _composeOverlay(LibretroOverlayEntry overlay, String console, String key) async {
    final folder = Directory(path.join(skins.cacheDirectory, 'OverlayPreviews'));
    final manifest = File(path.join(folder.path, '$key.json'));
    Directory? staging;
    try {
      if (_disposed) return {};
      if (await manifest.exists()) {
        try {
          final orientations = (jsonDecode(await manifest.readAsString()) as List).whereType<String>();
          final cached = <String, Uint8List>{};
          for (final orientation in orientations) {
            if (orientation != 'portrait' && orientation != 'landscape') throw const FormatException('orientation');
            cached[orientation] = await File(path.join(folder.path, '$key-$orientation.png')).readAsBytes();
          }
          return cached;
        } catch (_) {
          await manifest.delete(); // Eviction/interruption: regenerate the entire preview.
        }
      }
      final conversion = await _convert(overlay, console);
      if (!conversion.converted) return {};
      await folder.create(recursive: true);
      // A parser-safe skin id. No installed skin or selection is changed.
      final stagingRoot = await Directory(path.join(folder.path, 'staging')).create(recursive: true);
      staging = await stagingRoot.createTemp();
      final skin = await Directory(path.join(staging.path, key)).create();
      final info = utf8.encode(jsonEncode(conversion.info));
      await File(path.join(skin.path, 'info.json')).writeAsBytes(info);
      var total = info.length;
      for (final file in conversion.files.entries) {
        final bytes = await _readOverlayFile(overlay, file.value,
            min(16 * 1024 * 1024, LibretroSkinService.maxArchiveBytes - total));
        total += bytes.length;
        final target = File(path.join(skin.path, file.key));
        await target.parent.create(recursive: true);
        await target.writeAsBytes(bytes);
      }
      final result = <String, Uint8List>{};
      for (final orientation in conversion.orientations) {
        final portrait = orientation == 'portrait';
        final width = overlay.device == 'ipad' ? (portrait ? 768.0 : 1024.0) : (portrait ? 390.0 : 844.0);
        final height = overlay.device == 'ipad' ? (portrait ? 1024.0 : 768.0) : (portrait ? 844.0 : 390.0);
        final renderer = _renderPreview;
        final png = renderer != null
            ? await renderer(skin.path, console, orientation, width, height)
            : await LibretroInternalBridge.skinPreview(
                skinDirectory: skin.path, console: console, orientation: orientation,
                width: width, height: height, scale: 1,
                consoleGeometry: skins.consoleGeometry, cacheDirectory: staging.path);
        if (png == null || png.isEmpty) return {}; // No partial preview presented as complete.
        result[orientation] = png;
      }
      // Commit the manifest last; interrupted writes are never used as complete.
      for (final entry in result.entries) {
        await File(path.join(folder.path, '$key-${entry.key}.png')).writeAsBytes(entry.value, flush: true);
      }
      await manifest.writeAsString(jsonEncode(result.keys.toList()), flush: true);
      await _trimOverlayPreviews(folder, key);
      return result;
    } catch (error) {
      _log.w('Overlay preview unavailable (${overlay.path}): $error');
      return {};
    } finally {
      if (staging != null) {
        try { await staging.delete(recursive: true); } catch (_) {}
      }
    }
  }

  static Future<void> _trimOverlayPreviews(Directory folder, String keep) async {
    final files = <File, FileStat>{};
    await for (final entity in folder.list()) {
      if (entity is File) files[entity] = await entity.stat();
    }
    var bytes = files.values.fold<int>(0, (sum, stat) => sum + stat.size);
    final oldest = files.keys.toList()..sort((a, b) => files[a]!.modified.compareTo(files[b]!.modified));
    for (final file in oldest) {
      if (bytes <= 32 * 1024 * 1024) break;
      if (path.basename(file.path).startsWith(keep)) continue;
      bytes -= files[file]!.size;
      try { await file.delete(); } catch (_) {}
    }
  }

  void dispose() {
    _disposed = true;
    provenance.dispose();
    if (_ownsClient) _client.close();
  }

  static String _randomName() {
    final random = Random.secure();
    return List<String>.generate(8, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }
}
