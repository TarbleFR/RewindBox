import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:neo_cheat_catalog/neo_cheat_catalog.dart';
import 'package:neo_shader_kit/neo_shader_kit.dart';
import 'package:neo_texture_catalog/neo_texture_catalog.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../l10n/catalogue_update_locale.dart';
import 'enhancements/enhancement_catalog.dart';
import 'global_notification_service.dart';
import 'libretro_skin_catalog_service.dart';
import 'libretro_skin_catalogs.dart';
import 'logger_service.dart';
import 's2arm_pso_catalog_service.dart';

/// Unified catalogues kept automatically up to date without an app release.
/// Engine-coupled shader bundles (Dolphin Sys/Shaders) remain pinned to their engine.
enum UpdatableCatalogue {
  enhancements,
  hdTextures,
  unifiedCheats,
  skinOverlays,
  communitySkins,
  slangShaders,
  s2armPso,
}

/// One revision of a catalogue: as the app holds it, or as it is published.
@immutable
class CatalogueRevision {
  const CatalogueRevision({required this.revision, this.date = '', this.count = 0, this.url = ''});

  final String revision;

  /// Day of the publication (HD textures: `generated_at`).
  final String date;

  /// Entries, games, presets or packs held by this revision.
  final int count;

  /// Where the published version is read (enhancements: the folder of the
  /// app's own revision, which serves the newest index of its record format).
  final String url;

  Map<String, Object?> toJson() => {
    'revision': revision,
    if (date.isNotEmpty) 'date': date,
    'count': count,
    if (url.isNotEmpty) 'url': url,
  };

  static CatalogueRevision? fromJson(Object? json) {
    if (json is! Map) return null;
    final revision = json['revision'];
    if (revision is! String || revision.isEmpty) return null;
    final count = json['count'];
    return CatalogueRevision(
      revision: revision,
      date: json['date'] is String ? json['date'] as String : '',
      count: count is int ? count : 0,
      url: json['url'] is String ? json['url'] as String : '',
    );
  }
}

/// Answer of a conditional request: [notModified], or the body and its ETag.
@immutable
class CatalogueResponse {
  const CatalogueResponse.notModified() : notModified = true, bytes = null, etag = null;
  const CatalogueResponse.body(Uint8List this.bytes, this.etag) : notModified = false;

  final bool notModified;
  final Uint8List? bytes;
  final String? etag;
}

typedef CatalogueFetch = Future<CatalogueResponse> Function(Uri uri, {String? etag, required int limit});
typedef CatalogueApply = Future<bool> Function(UpdatableCatalogue catalogue, Uint8List bytes);

/// Automatically checks and applies updates for all unified catalogues in the background.
///
/// Light by design: the first check waits [firstCheckDelay] after launch; the
/// network is read at most once every [checkEvery] (again after
/// [retryAfterFailure] when offline), with a conditional request (the ETag of
/// the last answer), so an unchanged catalogue costs a `304 Not Modified` and
/// no body. When a newer index is published, it is validated in an isolate and
/// written atomically into the catalogue's cache without activating any item.
/// The bell announces updated catalogues once per revision.
class CatalogueUpdateService with WidgetsBindingObserver {
  CatalogueUpdateService({
    Future<CatalogueRevision?> Function()? localEnhancements,
    Future<CatalogueRevision?> Function()? localTextures,
    Future<CatalogueRevision?> Function()? localUnifiedCheats,
    Future<CatalogueRevision?> Function()? localSkinOverlays,
    Future<CatalogueRevision?> Function()? localCommunitySkins,
    Future<CatalogueRevision?> Function()? localSlangShaders,
    Future<CatalogueRevision?> Function()? localS2ArmPso,
    CatalogueFetch? fetch,
    CatalogueApply? applyCatalogue,
    Future<void> Function()? refreshLiveSkins,
    Future<File> Function()? stateFile,
    DateTime Function()? now,
    GlobalNotificationService? notifications,
  }) : _localEnhancements = localEnhancements ?? _readLocalEnhancements,
       _localTextures = localTextures ?? _readLocalTextures,
       _localUnifiedCheats = localUnifiedCheats ?? _readLocalUnifiedCheats,
       _localSkinOverlays = localSkinOverlays ?? _readLocalSkinOverlays,
       _localCommunitySkins = localCommunitySkins ?? _readLocalCommunitySkins,
       _localSlangShaders = localSlangShaders ?? _readLocalSlangShaders,
       _localS2ArmPso = localS2ArmPso ?? _readLocalS2ArmPso,
       _fetch = fetch ?? httpFetch,
       _applyCatalogue = applyCatalogue ?? _defaultApplyCatalogue,
       _refreshLiveSkins = refreshLiveSkins ?? _defaultRefreshLiveSkins,
       _stateFile = stateFile ?? _defaultStateFile,
       _now = now ?? DateTime.now,
       _notifications = notifications ?? GlobalNotificationService();

  static final CatalogueUpdateService instance = CatalogueUpdateService();

  /// Id of the bell notification.
  static const notificationId = 'catalogue-updates';
  static const firstCheckDelay = Duration(seconds: 45);
  static const checkEvery = Duration(hours: 24);
  static const retryAfterFailure = Duration(hours: 6);

  static final hdTexturesManifest = Uri.parse(
    'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/native/textures/catalogue/manifest.json.gz',
  );
  static final unifiedCheatsManifest = Uri.parse(
    'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/native/cheats/catalogue/v2/manifest.json.gz',
  );
  static final skinOverlaysCatalog = Uri.parse(LibretroSkinCatalogs.overlayCatalogUrl);
  static final communitySkinsCatalog = Uri.parse(LibretroSkinCatalogs.communitySkinsCatalogUrl);
  static final slangShadersCatalog = Uri.parse(
    'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/packages/neo_shader_kit/ios/Resources/slang-catalog.json',
  );
  static final s2armPsoCatalog = Uri.parse(S2ArmPsoCatalogService.publishedIndexUrl);

  final Future<CatalogueRevision?> Function() _localEnhancements;
  final Future<CatalogueRevision?> Function() _localTextures;
  final Future<CatalogueRevision?> Function() _localUnifiedCheats;
  final Future<CatalogueRevision?> Function() _localSkinOverlays;
  final Future<CatalogueRevision?> Function() _localCommunitySkins;
  final Future<CatalogueRevision?> Function() _localSlangShaders;
  final Future<CatalogueRevision?> Function() _localS2ArmPso;
  final CatalogueFetch _fetch;
  final CatalogueApply _applyCatalogue;
  final Future<void> Function() _refreshLiveSkins;
  final Future<File> Function() _stateFile;
  final DateTime Function() _now;
  final GlobalNotificationService _notifications;
  final _log = LoggerService.instance;

  Timer? _timer;
  bool _started = false;
  bool _firstCheckDone = false;
  Future<void>? _running;

  _State? _cache;
  Future<void> _writing = Future.value();

  /// Revisions the notification on screen announces, by catalogue.
  Map<UpdatableCatalogue, String> _shown = const {};
  bool _withdrawing = false;

  /// Schedules the checks. Called once, after the first frame.
  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    _notifications.notifier.addListener(_watchDismissal);
    _timer = Timer(firstCheckDelay, () {
      _firstCheckDone = true;
      unawaited(check());
      // Each tick costs nothing unless a check is due or a notification waits.
      _timer = Timer.periodic(const Duration(hours: 1), (_) => unawaited(check()));
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _firstCheckDone) unawaited(check());
  }

  /// Checks and automatically applies newer published catalogues when due (or [force]).
  /// [reread] refreshes local revisions after an explicit manual screen action.
  Future<void> check({bool force = false, bool reread = false}) =>
      _running ??= _check(force, reread).whenComplete(() => _running = null);

  /// Read-only snapshot of the currently active revision for each updatable
  /// catalogue. Catalogues unavailable on the current platform are omitted.
  Future<Map<UpdatableCatalogue, CatalogueRevision>> localRevisions() async {
    final result = <UpdatableCatalogue, CatalogueRevision>{};
    for (final catalogue in UpdatableCatalogue.values) {
      try {
        final revision = await _readLocal(catalogue);
        if (revision != null) result[catalogue] = revision;
      } catch (error) {
        _log.d('Catalogue updates: ${catalogue.name} snapshot unavailable: $error');
      }
    }
    return result;
  }

  Future<void> _check(bool force, bool reread) async {
    final state = await _state();
    final now = _now();
    final due = force || _isDue(state, now);
    var changed = false;

    for (final catalogue in UpdatableCatalogue.values) {
      final remote = state.remote[catalogue];
      final known = state.local[catalogue];
      if (!due && !reread && known != null && (remote == null || !_isNewer(catalogue, remote, known))) {
        continue;
      }
      CatalogueRevision? local;
      try {
        local = await _readLocal(catalogue);
      } catch (error) {
        _log.d('Catalogue updates: ${catalogue.name} not readable here: $error');
      }
      if (local == null) {
        changed |= state.local.remove(catalogue) != null;
      } else if (known?.revision != local.revision || known?.url != local.url || known?.count != local.count) {
        state.local[catalogue] = local;
        changed = true;
      }
    }

    if (due) {
      var failed = false;
      for (final catalogue in UpdatableCatalogue.values) {
        final local = state.local[catalogue];
        if (local == null) continue;
        final uri = _uriFor(catalogue, local);
        if (uri == null) continue;
        final limits = _limitsFor(catalogue);
        try {
          final previous = state.remote[catalogue];
          final sameUrl = state.etags[catalogue]?.url == uri.toString();
          final response = await _fetch(
            uri,
            etag: sameUrl && previous != null ? state.etags[catalogue]?.etag : null,
            limit: limits.packed,
          );
          if (response.notModified && sameUrl && previous != null) continue;
          final bytes = response.bytes;
          if (bytes == null) throw const FormatException('empty answer');
          final summary = await compute(_summarize, _SummaryRequest(catalogue, bytes));
          state.remote[catalogue] = summary;

          var appliedOk = true;
          if (_isNewer(catalogue, summary, local)) {
            appliedOk = await _applyCatalogue(catalogue, bytes);
            if (appliedOk) {
              final delta = summary.count - local.count;
              state.applied[catalogue] = (revision: summary.revision, delta: delta);
              state.local[catalogue] = summary.url.isEmpty && local.url.isNotEmpty
                  ? CatalogueRevision(
                      revision: summary.revision,
                      date: summary.date,
                      count: summary.count,
                      url: local.url,
                    )
                  : summary;
              _log.i('Catalogue updates: auto-updated ${catalogue.name} to ${summary.revision}');
            } else {
              failed = true;
              _log.w('Catalogue updates: ${catalogue.name} could not be applied');
            }
          }
          if (appliedOk) {
            state.etags[catalogue] = (url: uri.toString(), etag: response.etag ?? '');
          }
        } catch (error) {
          failed = true;
          _log.w('Catalogue updates: ${catalogue.name} check failed: $error');
        }
      }

      // Best-effort background refresh of live skin catalogs (Provenance / DeltaStyles / Delta Skins).
      try {
        await _refreshLiveSkins();
      } catch (error) {
        _log.d('Catalogue updates: live skin refresh skipped: $error');
      }

      if (failed) {
        state.failedAt = now;
      } else {
        state.checkedAt = now;
        state.failedAt = null;
      }
      changed = true;
    }

    if (changed) await _save();
    _publish(state);
  }

  bool _isDue(_State state, DateTime now) {
    final failed = state.failedAt;
    if (failed != null && now.difference(failed) < retryAfterFailure) return false;
    final checked = state.checkedAt;
    return checked == null || now.difference(checked) >= checkEvery || failed != null;
  }

  static ({int packed, int expanded}) _limitsFor(UpdatableCatalogue catalogue) => switch (catalogue) {
    UpdatableCatalogue.unifiedCheats => (packed: 12 << 20, expanded: 64 << 20),
    UpdatableCatalogue.slangShaders => (packed: 8 << 20, expanded: 16 << 20),
    UpdatableCatalogue.communitySkins => (packed: 8 << 20, expanded: 16 << 20),
    UpdatableCatalogue.enhancements => (packed: 4 << 20, expanded: 32 << 20),
    UpdatableCatalogue.hdTextures => (packed: 4 << 20, expanded: 32 << 20),
    UpdatableCatalogue.skinOverlays => (packed: 4 << 20, expanded: 8 << 20),
    UpdatableCatalogue.s2armPso => (packed: 4 << 20, expanded: 8 << 20),
  };

  static Uri? _uriFor(UpdatableCatalogue catalogue, CatalogueRevision local) => switch (catalogue) {
    UpdatableCatalogue.enhancements => local.url.isEmpty ? null : Uri.parse(local.url).resolve('index.json.gz'),
    UpdatableCatalogue.hdTextures => hdTexturesManifest,
    UpdatableCatalogue.unifiedCheats => unifiedCheatsManifest,
    UpdatableCatalogue.skinOverlays => skinOverlaysCatalog,
    UpdatableCatalogue.communitySkins => communitySkinsCatalog,
    UpdatableCatalogue.slangShaders => slangShadersCatalog,
    UpdatableCatalogue.s2armPso => s2armPsoCatalog,
  };

  /// Whether [remote] is a later publication than the app's [local] copy.
  static bool _isNewer(UpdatableCatalogue catalogue, CatalogueRevision remote, CatalogueRevision local) =>
      switch (catalogue) {
        UpdatableCatalogue.enhancements => remote.revision.compareTo(local.revision) > 0,
        UpdatableCatalogue.hdTextures =>
          remote.revision != local.revision && remote.date.compareTo(local.date) >= 0,
        UpdatableCatalogue.unifiedCheats => remote.count > 0 && remote.revision != local.revision,
        UpdatableCatalogue.skinOverlays => remote.count > 0 && remote.revision != local.revision,
        UpdatableCatalogue.communitySkins => remote.count > 0 && remote.revision != local.revision,
        UpdatableCatalogue.slangShaders => remote.count >= local.count && remote.revision != local.revision,
        UpdatableCatalogue.s2armPso => remote.count >= local.count && remote.revision != local.revision,
      };

  void _publish(_State state) {
    final fresh = <UpdatableCatalogue, ({String revision, int delta})>{};
    for (final catalogue in UpdatableCatalogue.values) {
      final applied = state.applied[catalogue];
      if (applied == null) continue;
      if (state.dismissed[catalogue] == applied.revision) continue;
      fresh[catalogue] = applied;
    }
    if (fresh.isEmpty) {
      if (_shown.isNotEmpty) {
        _shown = const {};
        _withdrawing = true;
        _notifications.dismiss(notificationId);
        _withdrawing = false;
      }
      return;
    }

    final shown = {for (final entry in fresh.entries) entry.key: entry.value.revision};
    final onScreen = _notifications.notifier.value.any((notification) => notification.id == notificationId);
    if (onScreen && mapEquals(shown, _shown)) return;
    _shown = shown;
    final overlayDelta = fresh[UpdatableCatalogue.skinOverlays]?.delta;
    final communityDelta = fresh[UpdatableCatalogue.communitySkins]?.delta;
    final skinsAdded = (overlayDelta == null && communityDelta == null)
        ? null
        : (overlayDelta ?? 0) + (communityDelta ?? 0);
    _notifications.show(
      id: notificationId,
      title: CatalogueUpdateLocale.title(),
      message: CatalogueUpdateLocale.message(
        enhancementsAdded: fresh[UpdatableCatalogue.enhancements]?.delta,
        texturesAdded: fresh[UpdatableCatalogue.hdTextures]?.delta,
        cheatsAdded: fresh[UpdatableCatalogue.unifiedCheats]?.delta,
        skinsAdded: skinsAdded,
        shadersAdded: fresh[UpdatableCatalogue.slangShaders]?.delta,
        s2armPsoAdded: fresh[UpdatableCatalogue.s2armPso]?.delta,
      ),
      icon: Icons.system_update_alt,
      type: GlobalNotificationType.info,
    );
  }

  /// The user dismissed the notification (or cleared all): remember the
  /// revisions it announced so it does not come back for them.
  void _watchDismissal() {
    if (_withdrawing || _shown.isEmpty) return;
    if (_notifications.notifier.value.any((notification) => notification.id == notificationId)) return;
    final dismissed = _shown;
    _shown = const {};
    final cached = _cache;
    if (cached != null) {
      cached.dismissed.addAll(dismissed);
      unawaited(_save());
      return;
    }
    unawaited(() async {
      (await _state()).dismissed.addAll(dismissed);
      await _save();
    }());
  }

  // ------------------------------------------------------------ the app's catalogues

  Future<CatalogueRevision?> _readLocal(UpdatableCatalogue catalogue) => switch (catalogue) {
    UpdatableCatalogue.enhancements => _localEnhancements(),
    UpdatableCatalogue.hdTextures => _localTextures(),
    UpdatableCatalogue.unifiedCheats => _localUnifiedCheats(),
    UpdatableCatalogue.skinOverlays => _localSkinOverlays(),
    UpdatableCatalogue.communitySkins => _localCommunitySkins(),
    UpdatableCatalogue.slangShaders => _localSlangShaders(),
    UpdatableCatalogue.s2armPso => _localS2ArmPso(),
  };

  static Future<CatalogueRevision?> _readLocalEnhancements() async {
    final index = await EnhancementCatalog.instance.index();
    return CatalogueRevision(revision: index.revision, count: _entryCount(index.totals), url: index.baseUrl);
  }

  static Future<CatalogueRevision?> _readLocalTextures() async {
    if (!Platform.isIOS) return null;
    final snapshot = await NeoTextureCatalog.snapshot();
    final revision = snapshot['revision'];
    if (revision is! String || revision.isEmpty) return null;
    final count = snapshot['pack_count'];
    return CatalogueRevision(
      revision: revision,
      date: snapshot['generated_at']?.toString() ?? '',
      count: count is int ? count : 0,
    );
  }

  static Future<CatalogueRevision?> _readLocalUnifiedCheats() async {
    if (!Platform.isIOS) return null;
    final snapshot = await NeoCheatCatalog.load();
    final revision = snapshot['revision'];
    if (revision is! String || revision.isEmpty) return null;
    final count = snapshot['game_count'];
    return CatalogueRevision(
      revision: revision,
      count: count is int ? count : 0,
    );
  }

  static Future<CatalogueRevision?> _readLocalSkinOverlays() async {
    final summary = await LibretroSkinCatalogs.currentOverlayIndexSummary();
    if (summary == null) return null;
    return CatalogueRevision(revision: summary.revision, count: summary.count);
  }

  static Future<CatalogueRevision?> _readLocalCommunitySkins() async {
    final summary = await LibretroSkinCatalogs.currentCommunitySkinsSummary();
    if (summary == null) return null;
    return CatalogueRevision(revision: summary.revision, count: summary.count);
  }

  static Future<CatalogueRevision?> _readLocalSlangShaders() async {
    if (!Platform.isIOS) return null;
    final snapshot = await NeoShaderKit.slangCatalogSnapshot();
    final revision = snapshot['revision'];
    if (revision is! String || revision.isEmpty) return null;
    final count = snapshot['preset_count'];
    return CatalogueRevision(
      revision: revision,
      count: count is int ? count : 0,
    );
  }

  static Future<CatalogueRevision?> _readLocalS2ArmPso() async {
    final summary = await S2ArmPsoCatalogService.currentIndexSummary();
    if (summary == null) return null;
    return CatalogueRevision(revision: summary.commit, count: summary.count);
  }

  static Future<bool> _defaultApplyCatalogue(UpdatableCatalogue catalogue, Uint8List bytes) async {
    switch (catalogue) {
      case UpdatableCatalogue.enhancements:
        return EnhancementCatalog.instance.applyPublishedIndex(bytes);
      case UpdatableCatalogue.hdTextures:
        if (!Platform.isIOS) return false;
        final snapshot = await NeoTextureCatalog.applyManifest(bytes);
        return snapshot['revision'] is String && (snapshot['revision'] as String).isNotEmpty;
      case UpdatableCatalogue.unifiedCheats:
        if (!Platform.isIOS) return false;
        final snapshot = await NeoCheatCatalog.applyManifest(bytes);
        return snapshot['revision'] is String && (snapshot['revision'] as String).isNotEmpty;
      case UpdatableCatalogue.skinOverlays:
        return LibretroSkinCatalogs.applyPublishedOverlayIndex(bytes);
      case UpdatableCatalogue.communitySkins:
        return LibretroSkinCatalogs.applyPublishedCommunitySkinsIndex(bytes);
      case UpdatableCatalogue.slangShaders:
        if (!Platform.isIOS) return false;
        final result = await NeoShaderKit.applySlangCatalog(bytes);
        return result['applied'] == true;
      case UpdatableCatalogue.s2armPso:
        return S2ArmPsoCatalogService.applyPublishedIndex(bytes);
    }
  }

  static Future<void> _defaultRefreshLiveSkins() async {
    final service = await LibretroSkinCatalogService.create();
    try {
      await service.load(refresh: true);
    } finally {
      service.dispose();
    }
  }

  static int _entryCount(Map<String, dynamic> totals) {
    var count = 0;
    for (final engine in totals.values) {
      final entries = engine is Map ? engine['entries'] : null;
      if (entries is! Map) continue;
      for (final value in entries.values) {
        if (value is int) count += value;
      }
    }
    return count;
  }

  // ------------------------------------------------------------ published catalogues

  static List<int> _decodePayloadBytes(_SummaryRequest request) {
    final limits = _limitsFor(request.catalogue);
    if (request.bytes.length > limits.packed) throw const FormatException('too large');
    final isGzip = request.bytes.length >= 2 && request.bytes[0] == 0x1f && request.bytes[1] == 0x8b;
    final expanded = isGzip ? GZipCodec().decode(request.bytes) : request.bytes;
    if (expanded.length > limits.expanded) throw const FormatException('too large');
    return expanded;
  }

  /// Revision, day and size of a published catalogue (run in an isolate).
  static CatalogueRevision _summarize(_SummaryRequest request) {
    final expanded = _decodePayloadBytes(request);
    final json = jsonDecode(utf8.decode(expanded));
    if (json is! Map) throw const FormatException('not an object');
    switch (request.catalogue) {
      case UpdatableCatalogue.enhancements:
        final revision = json['revision'];
        if (revision is! String || revision.isEmpty) throw const FormatException('no revision');
        if (json['catalogue'] != 'rewindbox-enhancements') throw const FormatException('not the enhancements index');
        final totals = json['totals'];
        return CatalogueRevision(
          revision: revision,
          count: totals is Map ? _entryCount(Map<String, dynamic>.from(totals)) : 0,
        );
      case UpdatableCatalogue.hdTextures:
        final revision = json['revision'];
        if (revision is! String || revision.isEmpty) throw const FormatException('no revision');
        if (json['catalogue_id'] != 'neostation-hd-textures') throw const FormatException('not the HD manifest');
        final packs = json['packs'];
        if (packs is! List) throw const FormatException('no packs');
        return CatalogueRevision(
          revision: revision,
          date: json['generated_at']?.toString() ?? '',
          count: packs.length,
        );
      case UpdatableCatalogue.unifiedCheats:
        if (json['schema_version'] != 1) throw const FormatException('not the cheat manifest');
        final revision = json['revision'];
        final games = json['games'];
        final packs = json['packs'];
        if (revision is! String || revision.isEmpty || games is! List || packs is! List) {
          throw const FormatException('invalid cheat manifest');
        }
        return CatalogueRevision(
          revision: revision,
          count: games.length,
        );
      case UpdatableCatalogue.skinOverlays:
        final entries = json['entries'];
        final sources = json['sources'];
        if (entries is! List || entries.isEmpty || sources is! Map) {
          throw const FormatException('invalid skin overlay catalog');
        }
        return CatalogueRevision(
          revision: sha256.convert(request.bytes).toString(),
          count: entries.length,
        );
      case UpdatableCatalogue.communitySkins:
        final skins = json['skins'];
        if (skins is! List || skins.isEmpty) {
          throw const FormatException('invalid community skins catalog');
        }
        return CatalogueRevision(
          revision: sha256.convert(request.bytes).toString(),
          count: skins.length,
        );
      case UpdatableCatalogue.slangShaders:
        final engine = json['engine'];
        final entries = json['entries'];
        if (engine != 'libretro' || entries is! List || entries.isEmpty) {
          throw const FormatException('invalid slang shader catalog');
        }
        var count = entries.length;
        final additions = json['additions'];
        if (additions is List) {
          for (final addition in additions) {
            if (addition is Map && addition['entries'] is List) {
              count += (addition['entries'] as List).length;
            }
          }
        }
        return CatalogueRevision(
          revision: sha256.convert(request.bytes).toString(),
          count: count,
        );
      case UpdatableCatalogue.s2armPso:
        final source = json['source'];
        final games = json['games'];
        if (json['schema'] != 1 || source is! Map || games is! Map || games.isEmpty) {
          throw const FormatException('invalid S2Arm PSO catalog');
        }
        final commit = source['commit'];
        if (commit is! String || commit.isEmpty) throw const FormatException('missing S2Arm commit');
        return CatalogueRevision(
          revision: commit,
          count: games.length,
        );
    }
  }

  /// HTTPS GET with `If-None-Match`, a hard size limit and timeouts.
  static Future<CatalogueResponse> httpFetch(Uri uri, {String? etag, required int limit}) async {
    if (uri.scheme != 'https') throw const FormatException('insecure url');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..idleTimeout = const Duration(seconds: 20);
    try {
      final request = await client.getUrl(uri);
      if (etag != null && etag.isNotEmpty) request.headers.set(HttpHeaders.ifNoneMatchHeader, etag);
      final response = await request.close().timeout(const Duration(seconds: 60));
      if (response.statusCode == HttpStatus.notModified) {
        await response.drain<void>();
        return const CatalogueResponse.notModified();
      }
      if (response.statusCode != HttpStatus.ok) throw HttpException('HTTP ${response.statusCode}', uri: uri);
      if (response.contentLength > limit) throw const FormatException('too large');
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 60))) {
        builder.add(chunk);
        if (builder.length > limit) throw const FormatException('too large');
      }
      return CatalogueResponse.body(builder.takeBytes(), response.headers.value(HttpHeaders.etagHeader));
    } finally {
      client.close(force: true);
    }
  }

  // ------------------------------------------------------------ state

  static Future<File> _defaultStateFile() async {
    final support = await getApplicationSupportDirectory();
    return File(path.join(support.path, 'RewindBox', 'Catalogues', 'updates.json'));
  }

  Future<_State> _state() async => _cache ??= await _readState();

  Future<void> _save() {
    final state = _cache;
    if (state == null) return Future.value();
    return _writing = _writing.then((_) => _writeState(state));
  }

  Future<_State> _readState() async {
    try {
      final file = await _stateFile();
      if (await file.exists() && await file.length() < 65536) {
        final json = jsonDecode(await file.readAsString());
        if (json is Map) return _State.fromJson(json);
      }
    } catch (error) {
      _log.w('Catalogue updates: state ignored: $error');
    }
    return _State();
  }

  Future<void> _writeState(_State state) async {
    try {
      final file = await _stateFile();
      await file.parent.create(recursive: true);
      final temporary = File('${file.path}.partial');
      await temporary.writeAsString(jsonEncode(state.toJson()), flush: true);
      await temporary.rename(file.path);
    } catch (error) {
      _log.w('Catalogue updates: state not saved: $error');
    }
  }

  /// Test hook: forgets the notification on screen and stops the timers.
  @visibleForTesting
  void debugReset() {
    _timer?.cancel();
    _timer = null;
    if (_started) {
      WidgetsBinding.instance.removeObserver(this);
      _notifications.notifier.removeListener(_watchDismissal);
    }
    _started = false;
    _firstCheckDone = false;
    _shown = const {};
    _cache = null;
  }

  /// Test hook: awaits any pending state file write.
  @visibleForTesting
  Future<void> debugFlushWrites() => _writing;

  /// Test hook: the notification listener, without [start].
  @visibleForTesting
  void debugWatchDismissal() => _notifications.notifier.addListener(_watchDismissal);
}

class _SummaryRequest {
  const _SummaryRequest(this.catalogue, this.bytes);
  final UpdatableCatalogue catalogue;
  final Uint8List bytes;
}

class _State {
  _State();

  DateTime? checkedAt;
  DateTime? failedAt;
  final Map<UpdatableCatalogue, CatalogueRevision> local = {};
  final Map<UpdatableCatalogue, CatalogueRevision> remote = {};
  final Map<UpdatableCatalogue, ({String url, String etag})> etags = {};
  final Map<UpdatableCatalogue, ({String revision, int delta})> applied = {};
  final Map<UpdatableCatalogue, String> dismissed = {};

  static DateTime? _time(Object? value) =>
      value is int ? DateTime.fromMillisecondsSinceEpoch(value * 1000, isUtc: true) : null;

  factory _State.fromJson(Map<dynamic, dynamic> json) {
    final state = _State()
      ..checkedAt = _time(json['checked_at'])
      ..failedAt = _time(json['failed_at']);
    final catalogues = json['catalogues'];
    if (catalogues is Map) {
      for (final catalogue in UpdatableCatalogue.values) {
        final entry = catalogues[catalogue.name];
        if (entry is! Map) continue;
        final local = CatalogueRevision.fromJson(entry['local']);
        final remote = CatalogueRevision.fromJson(entry['remote']);
        if (local != null) state.local[catalogue] = local;
        if (remote != null) state.remote[catalogue] = remote;
        if (entry['url'] is String && entry['etag'] is String) {
          state.etags[catalogue] = (url: entry['url'] as String, etag: entry['etag'] as String);
        }
        final appliedRev = entry['applied_revision'];
        final appliedDelta = entry['applied_delta'];
        if (appliedRev is String && appliedRev.isNotEmpty) {
          state.applied[catalogue] = (
            revision: appliedRev,
            delta: appliedDelta is int ? appliedDelta : 0,
          );
        }
        if (entry['dismissed'] is String) state.dismissed[catalogue] = entry['dismissed'] as String;
      }
    }
    return state;
  }

  Map<String, Object?> toJson() {
    int? seconds(DateTime? time) => time == null ? null : time.millisecondsSinceEpoch ~/ 1000;
    return {
      'schema': 2,
      if (checkedAt != null) 'checked_at': seconds(checkedAt),
      if (failedAt != null) 'failed_at': seconds(failedAt),
      'catalogues': {
        for (final catalogue in UpdatableCatalogue.values)
          catalogue.name: {
            if (local[catalogue] != null) 'local': local[catalogue]!.toJson(),
            if (remote[catalogue] != null) 'remote': remote[catalogue]!.toJson(),
            if (etags[catalogue] != null) 'url': etags[catalogue]!.url,
            if (etags[catalogue] != null) 'etag': etags[catalogue]!.etag,
            if (applied[catalogue] != null) 'applied_revision': applied[catalogue]!.revision,
            if (applied[catalogue] != null) 'applied_delta': applied[catalogue]!.delta,
            if (dismissed[catalogue] != null) 'dismissed': dismissed[catalogue],
          },
      },
    };
  }
}
