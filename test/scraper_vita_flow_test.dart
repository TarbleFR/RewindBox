// End-to-end PS Vita scraping flow (batch & single game):
// - strips `[TITLEID]` from `.psvita` stubs and never wastes ScreenScraper
//   requests hashing a 10-byte stub;
// - supports `video-normalized` and ScreenScraper game-id media fallback;
// - completes missing fanarts, videos, screenshots, wheels, and covers from
//   VitaMediaCatalogue (outside ScreenScraper's quota);
// - falls back to on-device `sce_sys/pic0.png` when online has no fanart and
//   upgrades local `sce_sys` copies when online HD fanart is available.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/providers/scraping_provider.dart';
import 'package:neostation/repositories/scraper_repository.dart';
import 'package:neostation/services/game_box/game_box_media_check.dart';
import 'package:neostation/services/game_box/game_box_media_service.dart';
import 'package:neostation/services/game_box/game_box_preferences.dart';
import 'package:neostation/services/screenscraper/screenscraper_client.dart';
import 'package:neostation/services/screenscraper_service.dart';
import 'package:neostation/services/vita_local_media_service.dart';
import 'package:neostation/services/vita_media_catalogue.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

List<int> _png(int tag) => [
      0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, //
      0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52,
      0, 0, 3, 0xc0, 0, 0, 2, 0x20,
      8, 6, 0, 0, 0, 0, 0, 0, 0, tag,
    ];

List<int> _jpg(int tag) => [
      0xff, 0xd8, 0xff, 0xe0, 0, 16, tag, 0, 0, 0, 0, 0, 0xff, 0xd9,
    ];

const _mp4 = [0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6f, 0x6d];

class _FakeScreenScraper {
  final requests = <Uri>[];
  Map<String, dynamic>? jeuInfosResponse;
  List<Map<String, dynamic>> rechercheGames = const [];
  final Map<String, List<int>> mediaFiles = {};

  http.Client get client => MockClient((request) async {
        final u = request.url;
        requests.add(u);
        if (u.path.endsWith('jeuInfos.php')) {
          if (jeuInfosResponse != null) {
            return http.Response(
              jsonEncode({
                'header': {'success': 'true'},
                'response': {
                  'ssuser': {'requeststoday': '1', 'maxrequestsperday': '20000'},
                  'jeu': jeuInfosResponse,
                },
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'header': {'success': 'false', 'error': 'Jeu non trouvée'},
            }),
            200,
          );
        }
        if (u.path.endsWith('jeuRecherche.php')) {
          return http.Response(
            jsonEncode({
              'header': {'success': 'true'},
              'response': {
                'ssuser': {'requeststoday': '2', 'maxrequestsperday': '20000'},
                'jeux': rechercheGames,
              },
            }),
            200,
          );
        }
        if (u.path.endsWith('mediaJeu.php') || u.path.endsWith('mediaVideoJeu.php')) {
          final token = u.queryParameters['media'] ?? '';
          final bytes = mediaFiles['gameid:$token'];
          if (bytes != null) return http.Response.bytes(bytes, 200);
          return http.Response('NOMEDIA', 200);
        }
        if (u.host == 'ss.media.test') {
          final bytes = mediaFiles[u.pathSegments.last];
          if (bytes != null) return http.Response.bytes(bytes, 200);
          return http.Response('NOMEDIA', 200);
        }
        return http.Response('not found', 404);
      });
}

void main() {
  final dbHelper = DatabaseTestHelper();
  late Directory root;
  late Directory vitaRoot;
  late _FakeScreenScraper ss;

  setUpAll(() {
    root = Directory.systemTemp.createTempSync('scraper_vita_flow');
  });

  tearDownAll(() {
    ScreenscraperClient.debugClient = null;
    VitaMediaCatalogue.clientOverride = null;
    VitaLocalMediaService.vitaDirectoryOverride = null;
    root.deleteSync(recursive: true);
  });

  Future<void> addVitaSystem() async {
    final db = await SqliteService.getDatabase();
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name, screenscraper_id) VALUES ('vita', 'Sony PS Vita', 'vita', 62)",
    );
    await db.execute(
      "INSERT INTO user_detected_systems (app_system_id, actual_folder_name) VALUES ('vita', 'vita')",
    );
    await db.execute(
      "INSERT INTO user_screenscraper_system_config (app_system_id, enabled) VALUES ('vita', 1)",
    );
    await db.execute(
      "INSERT INTO app_system_extensions (system_id, extension) VALUES ('vita', 'psvita')",
    );
  }

  Future<void> addVitaRom(String filename, String romPath, {String? titleId}) async {
    final db = await SqliteService.getDatabase();
    await db.rawInsert(
      'INSERT INTO user_roms (filename, rom_path, app_system_id, title_id) VALUES (?, ?, ?, ?)',
      [filename, romPath, 'vita', titleId],
    );
  }

  File mediaFile(String folder, String name) =>
      File(p.join(root.path, 'media', 'vita', folder, name));

  Future<ScrapingProvider> runBatchScrape(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      Builder(
        builder: (c) {
          context = c;
          return const SizedBox();
        },
      ),
    );
    await tester.pumpWidget(const SizedBox());
    final provider = ScrapingProvider()..startScraping(maxThreads: 1);
    await tester.runAsync(
      () => ScreenScraperService.startMetadataScraping(
        context,
        provider,
        shouldCancel: () => !provider.isScraping,
      ),
    );
    return provider;
  }

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(
      'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
      (_) async => const StandardMessageCodec().encodeMessage(<Object?>[null]),
    );
    final db = await dbHelper.setUp();
    SharedPreferences.setMockInitialValues({'custom_user_data_path': root.path});
    PackageInfo.setMockInitialValues(
      appName: 'RewindBox',
      packageName: 'test',
      version: '1.0',
      buildNumber: '1',
      buildSignature: '',
    );
    GameBoxMediaChecker.clearCache();
    final mediaDir = Directory(p.join(root.path, 'media'));
    if (mediaDir.existsSync()) mediaDir.deleteSync(recursive: true);
    vitaRoot = Directory(p.join(root.path, 'Vita'));
    if (vitaRoot.existsSync()) vitaRoot.deleteSync(recursive: true);
    vitaRoot.createSync(recursive: true);

    await db.execute(
      "ALTER TABLE user_screenscraper_config ADD COLUMN region_priority TEXT DEFAULT '[\"wor\",\"eu\",\"us\",\"jp\"]'",
    );
    await db.execute(
      "INSERT INTO user_screenscraper_credentials (id, username, password, maxthreads, preferred_language) "
      "VALUES (1, 'user', '${base64Encode(utf8.encode('secret'))}', '1', 'fr')",
    );
    await ScraperRepository.saveEnabledMediaTypes(
      const ['box2D', 'fanart', 'ss', 'wheel', 'video'],
    );
    await GameBoxPreferences.setScrapeExtraSources(true);

    ss = _FakeScreenScraper();
    ScreenscraperClient.debugClient = ss.client;
    ScreenscraperClient.busyDelay = (_) => Duration.zero;
    ScreenScraperService.retryPause = Duration.zero;
    GameBoxMediaService.debugFetch = null;

    VitaLocalMediaService.vitaDirectoryOverride = () async => vitaRoot;
    VitaMediaCatalogue.interval = Duration.zero;
    VitaMediaCatalogue.clearCache();
    VitaMediaCatalogue.clientOverride = MockClient((_) async => http.Response('404', 404));
  });

  tearDown(() async => dbHelper.tearDown());

  testWidgets(
    'ScreenScraper missing fanart & video on Dungeon Hunter Alliance: PSN trailer + local sce_sys pic0 fill gaps without stub MD5',
    (tester) async {
      const stubName = 'Dungeon Hunter Alliance [PCSE00001].psvita';
      const baseName = 'Dungeon Hunter Alliance [PCSE00001]';
      final stubFile = File(p.join(root.path, 'Hinoki', 'Games', stubName))
        ..createSync(recursive: true)
        ..writeAsStringSync('PCSE00001\n');
      final pic0 = File(
        p.join(vitaRoot.path, 'ux0', 'app', 'PCSE00001', 'sce_sys', 'pic0.png'),
      )
        ..createSync(recursive: true)
        ..writeAsBytesSync(_png(7));

      ss.mediaFiles['box.png'] = _png(1);
      ss.jeuInfosResponse = {
        'id': '99901',
        'noms': [
          {'region': 'wor', 'text': 'Dungeon Hunter: Alliance'},
        ],
        'synopsis': [
          {'langue': 'fr', 'text': 'Hack and slash sur PS Vita.'},
        ],
        'medias': [
          {'type': 'box-2D', 'region': 'eu', 'format': 'png', 'url': 'https://ss.media.test/box.png'},
        ],
      };

      VitaMediaCatalogue.clientOverride = MockClient((request) async {
        final u = request.url;
        if (u.host == VitaMediaCatalogue.steamStoreHost) {
          return http.Response(jsonEncode({'items': []}), 200);
        }
        if (u.host == VitaMediaCatalogue.psnHost && u.path.contains('/tumbler/US/en/')) {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'links': [
                  {
                    'id': 'UP2006-NPUB30227_00-DHRALLIANCETRIA2',
                    'name': 'Dungeon Hunter: Alliance',
                    'playable_platform': ['PS3™'],
                    'game_contentType': 'PSN Game',
                  },
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (u.host == VitaMediaCatalogue.psnHost &&
            u.path.endsWith('/UP2006-NPUB30227_00-DHRALLIANCETRIA2')) {
          return http.Response(
            jsonEncode({
              'name': 'Dungeon Hunter: Alliance',
              'promomedia': [
                {
                  'materials': [
                    {
                      'urls': [
                        {
                          'type': 28,
                          'url': 'https://nsx.np.dl.playstation.net/nsx/material/b/dh.mp4',
                        },
                      ],
                    },
                  ],
                },
              ],
            }),
            200,
          );
        }
        if (u.host == 'nsx.np.dl.playstation.net') {
          return http.Response.bytes(_mp4, 200, headers: {'content-type': 'video/mp4'});
        }
        return http.Response('not found', 404);
      });

      await tester.runAsync(() async {
        await addVitaSystem();
        await addVitaRom(stubName, stubFile.path);
      });

      final provider = await runBatchScrape(tester);

      expect(provider.successfulGames, 1);
      // Verify ScreenScraper received clean bare title + Vita serial, NEVER MD5 of .psvita stub.
      final firstLookup = ss.requests.firstWhere((u) => u.path.endsWith('jeuInfos.php'));
      expect(firstLookup.queryParameters['romnom'], 'Dungeon Hunter Alliance');
      expect(firstLookup.queryParameters['serialnum'], 'PCSE00001');
      expect(
        ss.requests.any((u) => (u.queryParameters['md5'] ?? '').isNotEmpty),
        isFalse,
      );

      // Verify mediaVideoJeu.php tried video-normalized before video.
      final videoFallbacks = ss.requests
          .where((u) => u.path.endsWith('mediaVideoJeu.php'))
          .map((u) => u.queryParameters['media'])
          .toList();
      expect(videoFallbacks, containsAllInOrder(['video-normalized', 'video']));

      // Official PSN trailer MP4 saved + local sce_sys pic0.png used as fanart wallpaper!
      expect(mediaFile('box2d', '$baseName.png').readAsBytesSync(), _png(1));
      expect(mediaFile('videos', '$baseName.mp4').readAsBytesSync(), _mp4);
      expect(mediaFile('fanarts', '$baseName.png').readAsBytesSync(), pic0.readAsBytesSync());
    },
  );

  testWidgets(
    'Online HD Steam fanart upgrades a pre-populated local sce_sys pic0.png copy',
    (tester) async {
      const stubName = 'Persona 4 Golden [PCSE00120].psvita';
      const baseName = 'Persona 4 Golden [PCSE00120]';
      final stubFile = File(p.join(root.path, 'Hinoki', 'Games', stubName))
        ..createSync(recursive: true)
        ..writeAsStringSync('PCSE00120\n');
      File(p.join(vitaRoot.path, 'ux0', 'app', 'PCSE00120', 'sce_sys', 'pic0.png'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(_png(3));

      // Pre-populate local sce_sys fanart (as HinokiInternalService.syncInstalledTitles does).
      await tester.runAsync(() async {
        await addVitaSystem();
        await addVitaRom(stubName, stubFile.path, titleId: 'PCSE00120');
        final extracted = await VitaLocalMediaService.ensureLocalFanart(
          titleId: 'PCSE00120',
          romName: stubName,
        );
        expect(extracted, isTrue);
      });

      ss.jeuInfosResponse = {
        'id': '99902',
        'noms': [
          {'region': 'wor', 'text': 'Persona 4 Golden'},
        ],
        'medias': const [],
      };

      VitaMediaCatalogue.clientOverride = MockClient((request) async {
        final u = request.url;
        if (u.host == VitaMediaCatalogue.steamStoreHost && u.path.contains('storesearch')) {
          return http.Response(
            jsonEncode({
              'items': [
                {'id': 1113000, 'name': 'Persona 4 Golden'},
              ],
            }),
            200,
          );
        }
        if (u.host == VitaMediaCatalogue.steamAssetsHost) {
          if (request.method == 'HEAD') return http.Response('', 200);
          if (u.path.endsWith('library_hero.jpg')) {
            return http.Response.bytes(_jpg(55), 200);
          }
          if (u.path.endsWith('logo.png')) {
            return http.Response.bytes(_png(66), 200);
          }
        }
        return http.Response('not found', 404);
      });

      final provider = await runBatchScrape(tester);

      expect(provider.successfulGames, 1);
      // Local pic0.png was upgraded to Steam's HD library_hero.jpg (and old .png sibling removed).
      expect(mediaFile('fanarts', '$baseName.jpg').readAsBytesSync(), _jpg(55));
      expect(mediaFile('fanarts', '$baseName.png').existsSync(), isFalse);
      expect(mediaFile('wheels', '$baseName.png').readAsBytesSync(), _png(66));
    },
  );

  testWidgets(
    'Single-game PS Vita scrape works via VitaMediaCatalogue + local sce_sys even without ScreenScraper credentials',
    (tester) async {
      const stubName = 'Killzone Mercenary [PCSA00107].psvita';
      const baseName = 'Killzone Mercenary [PCSA00107]';
      final stubFile = File(p.join(root.path, 'Hinoki', 'Games', stubName))
        ..createSync(recursive: true)
        ..writeAsStringSync('PCSA00107\n');
      final bg = File(
        p.join(vitaRoot.path, 'ux0', 'app', 'PCSA00107', 'sce_sys', 'livearea', 'contents', 'bg.png'),
      )
        ..createSync(recursive: true)
        ..writeAsBytesSync(_png(44));

      await tester.runAsync(() async {
        await addVitaSystem();
        await ScreenScraperService.clearCredentials();
      });

      VitaMediaCatalogue.clientOverride = MockClient((request) async {
        final u = request.url;
        if (u.host == VitaMediaCatalogue.archiveHost && u.path == '/advancedsearch.php') {
          return http.Response(
            jsonEncode({
              'response': {
                'docs': [
                  {
                    'identifier': 'g4tv.com-video61856',
                    'title': 'g4tv.com-video61856: Killzone Mercenary Gameplay Trailer',
                    'item_size': 15000000,
                  },
                ],
              },
            }),
            200,
          );
        }
        if (u.host == VitaMediaCatalogue.archiveHost &&
            u.path == '/metadata/g4tv.com-video61856') {
          return http.Response(
            jsonEncode({
              'files': [
                {
                  'name': 'trailer.mp4',
                  'size': '8000000',
                  'length': '80.0',
                  'format': 'h.264',
                },
              ],
            }),
            200,
          );
        }
        if (u.host == VitaMediaCatalogue.archiveHost && u.path.endsWith('/trailer.mp4')) {
          return http.Response.bytes(_mp4, 200, headers: {'content-type': 'video/mp4'});
        }
        return http.Response('not found', 404);
      });

      final result = await tester.runAsync(
        () => ScreenScraperService.scrapeSingleGame(
          appSystemId: 'vita',
          romName: stubName,
          systemFolder: 'vita',
          romPath: stubFile.path,
        ),
      );

      expect(result?['success'], isTrue);
      expect(ss.requests, isEmpty, reason: 'no ScreenScraper call without credentials');
      expect(mediaFile('videos', '$baseName.mp4').readAsBytesSync(), _mp4);
      expect(mediaFile('fanarts', '$baseName.png').readAsBytesSync(), bg.readAsBytesSync());
    },
  );

  testWidgets(
    'ScreenScraper jeuRecherche.php fallback resolves PS Vita video-normalized when jeuInfos.php misses',
    (tester) async {
      const stubName = 'Gravity Rush [PCSF00024].psvita';
      const baseName = 'Gravity Rush [PCSF00024]';
      final stubFile = File(p.join(root.path, 'Hinoki', 'Games', stubName))
        ..createSync(recursive: true)
        ..writeAsStringSync('PCSF00024\n');

      ss.jeuInfosResponse = null;
      ss.mediaFiles['gr-norm.mp4'] = _mp4;
      ss.rechercheGames = [
        {
          'id': '77710',
          'noms': [
            {'region': 'eu', 'text': 'Gravity Rush'},
          ],
          'medias': [
            {
              'type': 'video-normalized',
              'region': 'wor',
              'format': 'mp4',
              'url': 'https://ss.media.test/gr-norm.mp4',
            },
          ],
        },
      ];

      await tester.runAsync(() async {
        await addVitaSystem();
        await addVitaRom(stubName, stubFile.path, titleId: 'PCSF00024');
        await ScraperRepository.saveEnabledMediaTypes(const ['video']);
      });

      final provider = await runBatchScrape(tester);

      expect(provider.successfulGames, 1);
      final searchReq = ss.requests.firstWhere((u) => u.path.endsWith('jeuRecherche.php'));
      expect(searchReq.queryParameters['systemeid'], '62');
      expect(searchReq.queryParameters['recherche'], 'Gravity Rush');
      expect(mediaFile('videos', '$baseName.mp4').readAsBytesSync(), _mp4);
    },
  );

  testWidgets(
    'extraSources off skips VitaMediaCatalogue while still using on-device sce_sys wallpaper',
    (tester) async {
      const stubName = 'Tearaway [PCSA00144].psvita';
      const baseName = 'Tearaway [PCSA00144]';
      final stubFile = File(p.join(root.path, 'Hinoki', 'Games', stubName))
        ..createSync(recursive: true)
        ..writeAsStringSync('PCSA00144\n');
      final pic0 = File(
        p.join(vitaRoot.path, 'ux0', 'app', 'PCSA00144', 'sce_sys', 'pic0.png'),
      )
        ..createSync(recursive: true)
        ..writeAsBytesSync(_png(88));

      var externalCalls = 0;
      VitaMediaCatalogue.clientOverride = MockClient((_) async {
        externalCalls++;
        return http.Response('404', 404);
      });

      await tester.runAsync(() async {
        await addVitaSystem();
        await addVitaRom(stubName, stubFile.path, titleId: 'PCSA00144');
        await GameBoxPreferences.setScrapeExtraSources(false);
      });

      final provider = await runBatchScrape(tester);

      expect(provider.successfulGames, 1);
      expect(externalCalls, 0, reason: 'extraSources disabled must not query external catalogues');
      expect(mediaFile('fanarts', '$baseName.png').readAsBytesSync(), pic0.readAsBytesSync());
    },
  );
}
