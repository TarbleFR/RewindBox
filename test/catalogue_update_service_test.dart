import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/catalogue_update_locale.dart';
import 'package:neostation/services/catalogue_update_service.dart';
import 'package:neostation/services/enhancements/enhancement_catalog.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/libretro_skin_catalogs.dart';
import 'package:neostation/services/s2arm_pso_catalog_service.dart';
import 'package:path/path.dart' as path;

Uint8List _gzipJson(Object value) =>
    Uint8List.fromList(GZipCodec().encode(utf8.encode(jsonEncode(value))));

Uint8List _plainJson(Object value) =>
    Uint8List.fromList(utf8.encode(jsonEncode(value)));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late File stateFile;
  late GlobalNotificationService notifications;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('cat-update-test-');
    stateFile = File(path.join(tempDir.path, 'updates.json'));
    notifications = GlobalNotificationService();
    notifications.dismiss(CatalogueUpdateService.notificationId);
  });

  tearDown(() {
    notifications.dismiss(CatalogueUpdateService.notificationId);
    S2ArmPsoCatalogService.resetForTesting();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('CatalogueUpdateService automatic background updates', () {
    test('downloads, applies all 7 unified catalogues, refreshes live skins, and uses 304 on next day', () async {
      var clock = DateTime.utc(2026, 12, 16, 12, 0);
      final locals = <UpdatableCatalogue, CatalogueRevision>{
        UpdatableCatalogue.enhancements: const CatalogueRevision(
          revision: '2026-12-01T0000Z.aaa111',
          count: 100,
          url: 'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/native/enhancements/catalogue/r/2026-12-01T0000Z.aaa111/',
        ),
        UpdatableCatalogue.hdTextures: const CatalogueRevision(
          revision: 'tex-rev-1',
          date: '2026-12-01',
          count: 50,
        ),
        UpdatableCatalogue.unifiedCheats: const CatalogueRevision(
          revision: 'cheat-rev-1',
          count: 1000,
        ),
        UpdatableCatalogue.skinOverlays: const CatalogueRevision(
          revision: 'overlay-sha-1',
          count: 40,
        ),
        UpdatableCatalogue.communitySkins: const CatalogueRevision(
          revision: 'community-sha-1',
          count: 3000,
        ),
        UpdatableCatalogue.slangShaders: const CatalogueRevision(
          revision: 'shader-sha-1',
          count: 980,
        ),
        UpdatableCatalogue.s2armPso: const CatalogueRevision(
          revision: '1111111111111111111111111111111111111111',
          count: 10,
        ),
      };

      final payloads = <String, ({Uint8List bytes, String etag})>{
        'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/native/enhancements/catalogue/r/2026-12-01T0000Z.aaa111/index.json.gz': (
          bytes: _gzipJson({
            'schema': 1,
            'catalogue': 'rewindbox-enhancements',
            'revision': '2026-12-16T0400Z.bbb222',
            'totals': {
              'rpcs3': {
                'entries': {'cheat': 112},
              },
            },
          }),
          etag: '"enh-v2"',
        ),
        CatalogueUpdateService.hdTexturesManifest.toString(): (
          bytes: _gzipJson({
            'schema_version': 1,
            'catalogue_id': 'neostation-hd-textures',
            'revision': 'tex-rev-2',
            'generated_at': '2026-12-16',
            'packs': List.generate(55, (i) => {'id': 'p$i'}),
          }),
          etag: '"tex-v2"',
        ),
        CatalogueUpdateService.unifiedCheatsManifest.toString(): (
          bytes: _gzipJson({
            'schema_version': 1,
            'revision': 'cheat-rev-2',
            'games': List.generate(1025, (i) => {'id': 'g$i'}),
            'packs': const [],
          }),
          etag: '"cheat-v2"',
        ),
        CatalogueUpdateService.skinOverlaysCatalog.toString(): (
          bytes: _plainJson({
            'sources': {'pocketarch': {}},
            'entries': List.generate(44, (i) => {'id': 's$i'}),
          }),
          etag: '"skin-v2"',
        ),
        CatalogueUpdateService.communitySkinsCatalog.toString(): (
          bytes: _plainJson({
            'version': 1,
            'skins': List.generate(3010, (i) => {'id': 'cs$i', 'name': 'Skin $i', 'downloadURL': 'https://example.com/$i.deltaskin'}),
          }),
          etag: '"comm-v2"',
        ),
        CatalogueUpdateService.slangShadersCatalog.toString(): (
          bytes: _plainJson({
            'engine': 'libretro',
            'entries': List.generate(985, (i) => {'id': 'sh$i'}),
          }),
          etag: '"shader-v2"',
        ),
        CatalogueUpdateService.s2armPsoCatalog.toString(): (
          bytes: _plainJson({
            'schema': 1,
            'source': {'commit': '2222222222222222222222222222222222222222'},
            'games': {
              for (var i = 0; i < 13; i++) '04000000000000${i.toRadixString(16).padLeft(2, '0')}': {},
            },
          }),
          etag: '"pso-v2"',
        ),
      };

      final seenEtags = <String, String?>{};
      final applied = <UpdatableCatalogue, Uint8List>{};
      var liveSkinRefreshes = 0;
      var returnNotModified = false;

      CatalogueUpdateService buildService() => CatalogueUpdateService(
        localEnhancements: () async => locals[UpdatableCatalogue.enhancements],
        localTextures: () async => locals[UpdatableCatalogue.hdTextures],
        localUnifiedCheats: () async => locals[UpdatableCatalogue.unifiedCheats],
        localSkinOverlays: () async => locals[UpdatableCatalogue.skinOverlays],
        localCommunitySkins: () async => locals[UpdatableCatalogue.communitySkins],
        localSlangShaders: () async => locals[UpdatableCatalogue.slangShaders],
        localS2ArmPso: () async => locals[UpdatableCatalogue.s2armPso],
        fetch: (uri, {etag, required limit}) async {
          seenEtags[uri.toString()] = etag;
          if (returnNotModified && etag != null) {
            return const CatalogueResponse.notModified();
          }
          final item = payloads[uri.toString()]!;
          expect(item.bytes.length, lessThanOrEqualTo(limit));
          return CatalogueResponse.body(item.bytes, item.etag);
        },
        applyCatalogue: (catalogue, bytes) async {
          applied[catalogue] = bytes;
          return true;
        },
        refreshLiveSkins: () async {
          liveSkinRefreshes += 1;
        },
        stateFile: () async => stateFile,
        now: () => clock,
        notifications: notifications,
      );

      final service = buildService()..debugWatchDismissal();
      addTearDown(service.debugReset);

      await service.check();
      expect(applied.keys, containsAll(UpdatableCatalogue.values));
      expect(liveSkinRefreshes, 1);

      final activeNotif = notifications.notifier.value
          .where((n) => n.id == CatalogueUpdateService.notificationId)
          .toList();
      expect(activeNotif, hasLength(1));
      expect(activeNotif.single.message, contains('(+12 entries)'));
      expect(activeNotif.single.message, contains('(+5 packs)'));
      expect(activeNotif.single.message, contains('(+25 entries)'));
      expect(activeNotif.single.message, contains('(+14 entries)'));

      // Dismiss and recreate across app restart; 304 leaves bell dismissed.
      notifications.dismiss(CatalogueUpdateService.notificationId);
      await service.debugFlushWrites();
      service.debugReset();

      returnNotModified = true;
      clock = clock.add(const Duration(hours: 25));
      applied.clear();
      final restarted = buildService()..debugWatchDismissal();
      addTearDown(restarted.debugReset);

      await restarted.check();
      expect(applied, isEmpty);
      expect(seenEtags[CatalogueUpdateService.hdTexturesManifest.toString()], '"tex-v2"');
      expect(
        notifications.notifier.value.any((n) => n.id == CatalogueUpdateService.notificationId),
        isFalse,
      );
    });

    test('retries after retryAfterFailure when apply returns false without caching failed ETag', () async {
      var clock = DateTime.utc(2026, 12, 16, 12, 0);
      var shouldFailApply = true;
      var fetchCount = 0;
      String? lastSeenEtag = 'initial';

      final service = CatalogueUpdateService(
        localEnhancements: () async => null,
        localTextures: () async => null,
        localUnifiedCheats: () async => null,
        localSkinOverlays: () async => null,
        localCommunitySkins: () async => null,
        localSlangShaders: () async => null,
        localS2ArmPso: () async => const CatalogueRevision(
          revision: '1111111111111111111111111111111111111111',
          count: 10,
        ),
        fetch: (uri, {etag, required limit}) async {
          fetchCount += 1;
          lastSeenEtag = etag;
          return CatalogueResponse.body(
            _plainJson({
              'schema': 1,
              'source': {'commit': '2222222222222222222222222222222222222222'},
              'games': {
                for (var i = 0; i < 12; i++) '04000000000000${i.toRadixString(16).padLeft(2, '0')}': {},
              },
            }),
            '"pso-v2"',
          );
        },
        applyCatalogue: (catalogue, bytes) async => !shouldFailApply,
        refreshLiveSkins: () async {},
        stateFile: () async => stateFile,
        now: () => clock,
        notifications: notifications,
      );
      addTearDown(service.debugReset);

      await service.check();
      expect(fetchCount, 1);
      expect(lastSeenEtag, isNull);

      // Within 6h failure backoff: no network call.
      clock = clock.add(const Duration(hours: 2));
      await service.check();
      expect(fetchCount, 1);

      // After 6h retry window: retries without sending failed ETag and succeeds.
      shouldFailApply = false;
      clock = clock.add(const Duration(hours: 5));
      await service.check();
      expect(fetchCount, 2);
      expect(lastSeenEtag, isNull);
      expect(
        notifications.notifier.value.any((n) => n.id == CatalogueUpdateService.notificationId),
        isTrue,
      );
    });
  });

  group('Real OTA appliers round-trip', () {
    test('EnhancementCatalog.applyPublishedIndex saves newer index atomically', () async {
      final enhDir = Directory(path.join(tempDir.path, 'enh'));
      final bundledBytes = _gzipJson({
        'schema': 1,
        'format': 4,
        'catalogue': 'rewindbox-enhancements',
        'revision': '2026-12-01T0000Z.aaa',
        'base_url': 'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/native/enhancements/catalogue/r/2026-12-01T0000Z.aaa/',
        'sources': const [],
        'engines': const {},
        'shards': const {},
        'totals': const {},
      });
      final catalog = EnhancementCatalog(
        cacheRoot: () async => enhDir,
        bundledIndex: () async => bundledBytes,
      );
      expect((await catalog.index()).revision, '2026-12-01T0000Z.aaa');

      final newerBytes = _gzipJson({
        'schema': 1,
        'format': 4,
        'catalogue': 'rewindbox-enhancements',
        'revision': '2026-12-16T0400Z.bbb',
        'base_url': 'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/native/enhancements/catalogue/r/2026-12-16T0400Z.bbb/',
        'sources': const [],
        'engines': const {},
        'shards': const {},
        'totals': const {},
      });
      expect(await catalog.applyPublishedIndex(newerBytes), isTrue);
      expect((await catalog.index()).revision, '2026-12-16T0400Z.bbb');
      expect(await catalog.applyPublishedIndex(bundledBytes), isFalse);

      final reloaded = EnhancementCatalog(
        cacheRoot: () async => enhDir,
        bundledIndex: () async => bundledBytes,
      );
      expect((await reloaded.index()).revision, '2026-12-16T0400Z.bbb');
    });

    test('LibretroSkinCatalogs.applyPublishedOverlayIndex overrides bundled asset safely', () async {
      final overlayFile = File(path.join(tempDir.path, 'libretro_skin_overlays.json'));
      const bundledBody = '{"sources":{"pocketarch":{"repository":"stunrelay/PocketArch","commit":"aaa","license":"MIT"}},"entries":[{"id":"old","name":"Old","source":"pocketarch","consoles":["gba"],"path":"a.cfg"}]}';
      final published = _plainJson({
        'sources': {
          'pocketarch': {'repository': 'stunrelay/PocketArch', 'commit': 'bbb', 'license': 'MIT'},
        },
        'entries': [
          {'id': 'o1', 'name': 'One', 'source': 'pocketarch', 'consoles': ['gba'], 'path': '1.cfg'},
          {'id': 'o2', 'name': 'Two', 'source': 'pocketarch', 'consoles': ['snes'], 'path': '2.cfg'},
        ],
      });

      final applied = await LibretroSkinCatalogs.applyPublishedOverlayIndex(
        published,
        cacheFile: () async => overlayFile,
      );
      expect(applied, isTrue);

      final effective = await LibretroSkinCatalogs.readEffectiveOverlayIndex(
        cacheFile: () async => overlayFile,
        bundled: () async => bundledBody,
      );
      expect(LibretroSkinCatalogs.parseOverlayIndex(effective), hasLength(2));

      final summary = await LibretroSkinCatalogs.currentOverlayIndexSummary(
        cacheFile: () async => overlayFile,
        bundled: () async => bundledBody,
      );
      expect(summary?.count, 2);

      expect(
        () => LibretroSkinCatalogs.applyPublishedOverlayIndex(
          _plainJson({'entries': const []}),
          cacheFile: () async => overlayFile,
        ),
        throwsFormatException,
      );
    });

    test('LibretroSkinCatalogs.applyPublishedCommunitySkinsIndex overrides bundled asset safely', () async {
      final communityFile = File(path.join(tempDir.path, 'community_controller_skins.json'));
      const bundledBody =
          '{"version":1,"skins":[{"id":"old","name":"Old","systems":["gba"],"source":"manic-emu","downloadURL":"https://example.com/old.manicskin"}]}';
      final published = _plainJson({
        'version': 1,
        'skins': [
          {
            'id': 'c1',
            'name': 'One',
            'systems': ['gba'],
            'source': 'manic-emu',
            'downloadURL': 'https://example.com/one.manicskin',
          },
          {
            'id': 'c2',
            'name': 'Two',
            'systems': ['nds'],
            'source': 'skins4delta',
            'downloadURL': 'https://example.com/two.deltaskin',
          },
        ],
      });

      final applied = await LibretroSkinCatalogs.applyPublishedCommunitySkinsIndex(
        published,
        cacheFile: () async => communityFile,
      );
      expect(applied, isTrue);

      final effective = await LibretroSkinCatalogs.readEffectiveCommunitySkinsIndex(
        cacheFile: () async => communityFile,
        bundled: () async => bundledBody,
      );
      expect(LibretroSkinCatalogs.parseCommunitySkinsIndex(effective), hasLength(2));

      final summary = await LibretroSkinCatalogs.currentCommunitySkinsSummary(
        cacheFile: () async => communityFile,
        bundled: () async => bundledBody,
      );
      expect(summary?.count, 2);

      expect(
        () => LibretroSkinCatalogs.applyPublishedCommunitySkinsIndex(
          _plainJson({'version': 1, 'skins': const []}),
          cacheFile: () async => communityFile,
        ),
        throwsFormatException,
      );
    });

    test('S2ArmPsoCatalogService.applyPublishedIndex caches and loads updated game map', () async {
      final psoFile = File(path.join(tempDir.path, 's2arm_pso.json'));
      S2ArmPsoCatalogService.cachedIndexFile = () async => psoFile;
      S2ArmPsoCatalogService.loadIndexAsset = () async => jsonEncode({
        'schema': 1,
        'baseUrl': 'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/native/s2arm/pso_catalog/games',
        'source': {'commit': '1111111111111111111111111111111111111111'},
        'games': {
          '0400000000000001': {
            'file': '0400000000000001.tsv.gz',
            'gzSha256': 'a' * 64,
            'gzBytes': 100,
            'rawBytes': 200,
          },
        },
      });
      S2ArmPsoCatalogService.resetForTesting();

      final initial = await S2ArmPsoCatalogService.currentIndexSummary();
      expect(initial?.commit, '1111111111111111111111111111111111111111');
      expect(initial?.count, 1);

      final updated = _plainJson({
        'schema': 1,
        'baseUrl': 'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/native/s2arm/pso_catalog/games',
        'source': {'commit': '2222222222222222222222222222222222222222'},
        'games': {
          '0400000000000001': {
            'file': '0400000000000001.tsv.gz',
            'gzSha256': 'a' * 64,
            'gzBytes': 100,
            'rawBytes': 200,
          },
          '0400000000000002': {
            'file': '0400000000000002.tsv.gz',
            'gzSha256': 'b' * 64,
            'gzBytes': 120,
            'rawBytes': 240,
          },
        },
      });
      expect(await S2ArmPsoCatalogService.applyPublishedIndex(updated), isTrue);

      final refreshed = await S2ArmPsoCatalogService.currentIndexSummary();
      expect(refreshed?.commit, '2222222222222222222222222222222222222222');
      expect(refreshed?.count, 2);
      expect(await S2ArmPsoCatalogService.entryFor('0400000000000002'), isNotNull);
    });

    test('CatalogueUpdateLocale formats French and English multi-catalogue messages cleanly', () {
      expect(CatalogueUpdateLocale.title(const Locale('fr')), 'Catalogues mis à jour');
      expect(CatalogueUpdateLocale.title(const Locale('en')), 'Catalogues updated');
      final msg = CatalogueUpdateLocale.message(
        enhancementsAdded: 3,
        texturesAdded: 2,
        cheatsAdded: 10,
        skinsAdded: 1,
        shadersAdded: 4,
        s2armPsoAdded: 5,
        locale: const Locale('fr'),
      );
      expect(msg, contains('Cheats & Enhancements (+3 entrées)'));
      expect(msg, contains('Textures HD (+2 packs)'));
      expect(msg, contains('Cheats unifiés (+10 entrées)'));
      expect(msg, contains('Skins & overlays (+1 entrées)'));
      expect(msg, contains('Shaders (+4 entrées)'));
      expect(msg, contains('PSO S2Arm (+5 entrées)'));
    });
  });
}
