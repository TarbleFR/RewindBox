// Free legal PS Vita scraping sources (VitaMediaCatalogue, VitaLocalMediaService,
// and ScreenScraper video-normalized resolution), tested against synthetic
// answers and temporary files: no third-party media is stored in this repo.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/services/screenscraper/media_resolver.dart';
import 'package:neostation/services/vita_local_media_service.dart';
import 'package:neostation/services/vita_media_catalogue.dart';
import 'package:path/path.dart' as p;

List<int> _png(int tag) => [
      0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, //
      0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52,
      0, 0, 3, 0xc0, 0, 0, 2, 0x20, // 960 x 544
      8, 6, 0, 0, 0, 0, 0, 0, 0, tag,
    ];

List<int> _jpg(int tag) => [
      0xff, 0xd8, 0xff, 0xe0, 0, 16, tag, 0, 0, 0, 0, 0, 0xff, 0xd9,
    ];

void main() {
  group('ScreenScraper video-normalized & .psvita extension fixes', () {
    test('media_resolver prefers video-normalized over raw video and falls back', () {
      expect(
        ScreenscraperMediaResolver.typesOf('video'),
        const ['video-normalized', 'video'],
      );

      final both = [
        {'type': 'video', 'region': 'wor', 'format': 'mp4', 'url': 'https://ss.test/raw.mp4'},
        {
          'type': 'video-normalized',
          'region': 'wor',
          'format': 'mp4',
          'url': 'https://ss.test/norm.mp4',
        },
      ];
      final pickedBoth = ScreenscraperMediaResolver.selectBestMedia(
        both,
        'video',
        regionPriority: const {'wor': 100},
      );
      expect(pickedBoth?['type'], 'video-normalized');

      final rawOnly = [
        {'type': 'video', 'region': 'us', 'format': 'mp4', 'url': 'https://ss.test/raw.mp4'},
      ];
      final pickedRaw = ScreenscraperMediaResolver.selectBestMedia(
        rawOnly,
        'video',
        regionPriority: const {'us': 80},
      );
      expect(pickedRaw?['type'], 'video');
    });

    test('FileProvider.stripRomExtension strips .psvita and .vpk without system map', () {
      expect(
        FileProvider.stripRomExtension('Dungeon Hunter Alliance [PCSE00001].psvita'),
        'Dungeon Hunter Alliance [PCSE00001]',
      );
      expect(
        FileProvider.stripRomExtension('Gravity Rush.vpk'),
        'Gravity Rush',
      );
    });
  });

  group('VitaLocalMediaService', () {
    late Directory tmp;
    late Directory vitaRoot;
    late Directory mediaRoot;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('vita_local_media');
      vitaRoot = Directory(p.join(tmp.path, 'Vita'))..createSync(recursive: true);
      mediaRoot = Directory(p.join(tmp.path, 'media'))..createSync(recursive: true);
      VitaLocalMediaService.vitaDirectoryOverride = () async => vitaRoot;
    });

    tearDown(() {
      VitaLocalMediaService.vitaDirectoryOverride = null;
      tmp.deleteSync(recursive: true);
    });

    test('resolves Title ID from direct value, .psvita stub, or filename brackets', () async {
      expect(
        await VitaLocalMediaService.resolveTitleId(existingTitleId: 'pcse00001'),
        'PCSE00001',
      );
      final stub = File(p.join(tmp.path, 'Dungeon Hunter Alliance.psvita'))
        ..writeAsStringSync('PCSB00047\n');
      expect(
        await VitaLocalMediaService.resolveTitleId(romPath: stub.path),
        'PCSB00047',
      );
      expect(
        await VitaLocalMediaService.resolveTitleId(
          filename: 'Dynasty Warriors Next [PCSE00005].psvita',
        ),
        'PCSE00005',
      );
      expect(
        await VitaLocalMediaService.resolveTitleId(existingTitleId: '../escape'),
        isNull,
      );
    });

    test('prefers sce_sys/pic0.png, falls back to livearea/contents/bg.png, and detects local copy', () async {
      final bg = File(
        p.join(vitaRoot.path, 'ux0', 'app', 'PCSE00005', 'sce_sys', 'livearea', 'contents', 'bg.png'),
      )
        ..createSync(recursive: true)
        ..writeAsBytesSync(_png(11));

      final wroteBg = await VitaLocalMediaService.ensureLocalFanart(
        titleId: 'PCSE00005',
        romName: 'Dynasty Warriors Next [PCSE00005].psvita',
        mediaRootOverride: mediaRoot.path,
      );
      expect(wroteBg, isTrue);

      final outFile = File(
        p.join(mediaRoot.path, 'vita', 'fanarts', 'Dynasty Warriors Next [PCSE00005].png'),
      );
      expect(outFile.existsSync(), isTrue);
      expect(outFile.readAsBytesSync(), bg.readAsBytesSync());
      expect(
        await VitaLocalMediaService.isCopiedFromLocalSceSys(outFile.path, 'PCSE00005'),
        isTrue,
      );

      // Adding pic0.png later: ensureLocalFanart does not overwrite existing art unless forced.
      final pic0 = File(
        p.join(vitaRoot.path, 'ux0', 'app', 'PCSE00005', 'sce_sys', 'pic0.png'),
      )..writeAsBytesSync(_png(22));
      expect(
        await VitaLocalMediaService.ensureLocalFanart(
          titleId: 'PCSE00005',
          romName: 'Dynasty Warriors Next [PCSE00005].psvita',
          mediaRootOverride: mediaRoot.path,
        ),
        isFalse,
      );
      expect(outFile.readAsBytesSync(), bg.readAsBytesSync());

      // Replacing with a custom/online fanart makes isCopiedFromLocalSceSys false.
      outFile.writeAsBytesSync(_jpg(99));
      expect(
        await VitaLocalMediaService.isCopiedFromLocalSceSys(outFile.path, 'PCSE00005'),
        isFalse,
      );
      expect(
        (await VitaLocalMediaService.findLocalWallpaperSource('PCSE00005'))?.path,
        pic0.path,
      );
    });
  });

  group('VitaMediaCatalogue', () {
    setUp(() {
      VitaMediaCatalogue.interval = Duration.zero;
      VitaMediaCatalogue.clearCache();
    });

    tearDown(() {
      VitaMediaCatalogue.clientOverride = null;
      VitaMediaCatalogue.clearCache();
    });

    test('host allowlist only allows HTTPS on verified public CDNs', () {
      expect(
        VitaMediaCatalogue.isDirectMediaUri(
          Uri.parse('https://nsx.np.dl.playstation.net/nsx/material/a/test.mp4'),
        ),
        isTrue,
      );
      expect(
        VitaMediaCatalogue.isDirectMediaUri(
          Uri.parse('https://shared.fastly.steamstatic.com/store_item_assets/steam/apps/1113000/library_hero.jpg'),
        ),
        isTrue,
      );
      expect(
        VitaMediaCatalogue.isDirectMediaUri(
          Uri.parse('https://thumbnails.libretro.com/Sony%20-%20PlayStation%20Vita/Named_Snaps/Gravity%20Rush%20(USA).png'),
        ),
        isTrue,
      );
      expect(
        VitaMediaCatalogue.isDirectMediaUri(
          Uri.parse('https://ia800100.us.archive.org/12/items/test/trailer.mp4'),
        ),
        isTrue,
      );
      expect(
        VitaMediaCatalogue.isDirectMediaUri(Uri.parse('http://archive.org/download/x/y.mp4')),
        isFalse,
      );
      expect(
        VitaMediaCatalogue.isDirectMediaUri(Uri.parse('https://evil.example/payload.mp4')),
        isFalse,
      );
    });

    test('PlayStation Store fallback extracts official MP4 trailer, banner screenshot, and metadata', () async {
      VitaMediaCatalogue.clientOverride = MockClient((request) async {
        final u = request.url;
        if (u.host == VitaMediaCatalogue.steamStoreHost) {
          return http.Response(jsonEncode({'items': []}), 200);
        }
        if (u.host == VitaMediaCatalogue.psnHost && u.path.contains('/tumbler/FR/fr/')) {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'links': [
                  {
                    'id': 'EP2006-NPEB00289_00-DHRALLIANCETRIAL',
                    'name': 'Dungeon Hunter: Alliance',
                    'playable_platform': ['PS3™'],
                    'game_contentType': "Version d'évaluation",
                  },
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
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
              'provider_name': 'Gameloft',
              'release_date': '2011-04-12T00:00:00Z',
              'long_desc': '<p>Hack &amp; slash RPG.<br/>Play solo or co-op.</p>',
              'promomedia': [
                {
                  'type': 99,
                  'materials': [
                    {
                      'urls': [
                        {
                          'type': 28,
                          'url': 'https://nsx.np.dl.playstation.net/nsx/material/b/trailer.mp4?country=US',
                        },
                      ],
                    },
                  ],
                },
              ],
              'media_layouts': [
                {
                  'type': 'banner',
                  'image': 'http://d1v33d7b5ul6gp.cloudfront.net/UP2006-NPUB30227_00/frame_0010.jpg',
                },
              ],
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      });

      final info = await VitaMediaCatalogue.gameInfo(
        title: 'Dungeon Hunter Alliance [PCSE00001].psvita',
        titleId: 'PCSE00001',
        language: 'fr',
        neededMediaTypes: const {'video', 'ss', 'fanart'},
        needMetadata: true,
      );

      expect(info, isNotNull);
      expect(info!['editeur'], {'text': 'Gameloft'});
      expect(info['dates'], [
        {'region': 'us', 'text': '2011-04-12'},
      ]);
      expect(
        (info['synopsis'] as List).first['text'],
        'Hack & slash RPG.\nPlay solo or co-op.',
      );
      final medias = (info['medias'] as List).cast<Map<String, dynamic>>();
      expect(
        medias.any(
          (m) =>
              m['type'] == 'video' &&
              m['url'] == 'https://nsx.np.dl.playstation.net/nsx/material/b/trailer.mp4?country=US',
        ),
        isTrue,
      );
      expect(
        medias.any(
          (m) =>
              m['type'] == 'ss' &&
              m['url'] == 'https://d1v33d7b5ul6gp.cloudfront.net/UP2006-NPUB30227_00/frame_0010.jpg',
        ),
        isTrue,
      );
    });

    test('Steam Store exact title match supplies HD fanart hero, transparent wheel logo, and screenshot', () async {
      VitaMediaCatalogue.clientOverride = MockClient((request) async {
        final u = request.url;
        if (u.host == VitaMediaCatalogue.steamStoreHost && u.path.contains('storesearch')) {
          return http.Response(
            jsonEncode({
              'items': [
                {'id': 2334534, 'name': 'Persona 3 Reload - Persona 4 Golden Persona Set'},
                {'id': 1113000, 'name': 'Persona 4 Golden'},
              ],
            }),
            200,
          );
        }
        if (u.host == VitaMediaCatalogue.steamAssetsHost && request.method == 'HEAD') {
          if (u.path.endsWith('/1113000/library_hero.jpg') ||
              u.path.endsWith('/1113000/logo.png')) {
            return http.Response('', 200);
          }
        }
        if (u.host == VitaMediaCatalogue.steamStoreHost && u.path.contains('appdetails')) {
          return http.Response(
            jsonEncode({
              '1113000': {
                'success': true,
                'data': {
                  'type': 'game',
                  'screenshots': [
                    {
                      'path_full': 'https://shared.akamai.steamstatic.com/store_item_assets/steam/apps/1113000/ss1.jpg',
                    },
                  ],
                },
              },
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      });

      final info = await VitaMediaCatalogue.gameInfo(
        title: 'Persona 4 Golden',
        language: 'fr',
        neededMediaTypes: const {'fanart', 'wheel', 'ss'},
      );
      expect(info, isNotNull);
      final medias = (info!['medias'] as List).cast<Map<String, dynamic>>();
      expect(
        medias.firstWhere((m) => m['type'] == 'fanart')['url'],
        'https://shared.fastly.steamstatic.com/store_item_assets/steam/apps/1113000/library_hero.jpg',
      );
      expect(
        medias.firstWhere((m) => m['type'] == 'wheel')['url'],
        'https://shared.fastly.steamstatic.com/store_item_assets/steam/apps/1113000/logo.png',
      );
      expect(
        medias.firstWhere((m) => m['type'] == 'ss')['url'],
        'https://shared.akamai.steamstatic.com/store_item_assets/steam/apps/1113000/ss1.jpg',
      );
    });

    test('Libretro Thumbnails index prefers user region and caches directory listing', () async {
      var indexHits = 0;
      VitaMediaCatalogue.clientOverride = MockClient((request) async {
        final u = request.url;
        if (u.host == VitaMediaCatalogue.libretroHost) {
          indexHits++;
          return http.Response(
            '<html><body>'
            '<a href="Gravity%20Rush%20%28USA%29.png">Gravity Rush (USA).png</a>'
            '<a href="Gravity%20Rush%20%28Europe%29%20%28En%2CFr%29.png">Gravity Rush (Europe) (En,Fr).png</a>'
            '<a href="Gravity%20Rush%20%28Japan%29.png">Gravity Rush (Japan).png</a>'
            '</body></html>',
            200,
          );
        }
        if (u.host == VitaMediaCatalogue.steamStoreHost) {
          return http.Response(jsonEncode({'items': []}), 200);
        }
        if (u.host == VitaMediaCatalogue.psnHost) {
          return http.Response(jsonEncode({'links': []}), 200);
        }
        return http.Response('not found', 404);
      });

      final frInfo = await VitaMediaCatalogue.gameInfo(
        title: 'Gravity Rush',
        language: 'fr',
        neededMediaTypes: const {'ss'},
      );
      final usInfo = await VitaMediaCatalogue.gameInfo(
        title: 'Gravity Rush',
        language: 'en',
        neededMediaTypes: const {'ss'},
      );

      expect(indexHits, 1, reason: 'directory listing cached across lookups');
      expect(
        (frInfo!['medias'] as List).first['url'],
        contains('Gravity%20Rush%20%28Europe%29'),
      );
      expect(
        (usInfo!['medias'] as List).first['url'],
        contains('Gravity%20Rush%20%28USA%29'),
      );
    });

    test('Internet Archive trailer filter accepts real Vita trailers and rejects noise/sequels', () {
      expect(
        VitaMediaCatalogue.isValidArchiveTrailerMatch(
          'g4tv.com-video59269-flvhd: Gravity Rush Gameplay Trailer',
          'Gravity Rush',
        ),
        isTrue,
      );
      expect(
        VitaMediaCatalogue.isValidArchiveTrailerMatch(
          'g4tv.com-video53189-flvhd: Uncharted: Golden Abyss Gameplay Trailer',
          'Uncharted: Golden Abyss',
        ),
        isTrue,
      );
      expect(
        VitaMediaCatalogue.isValidArchiveTrailerMatch(
          'E3 2011 - WipEout 2048 Trailer (Vita)',
          'WipEout 2048',
        ),
        isTrue,
      );

      // Sequels, other consoles, reviews, glitches, longplays, quick looks -> rejected.
      expect(
        VitaMediaCatalogue.isValidArchiveTrailerMatch(
          'Gravity Rush 2 Gameplay at E3 2016',
          'Gravity Rush',
        ),
        isFalse,
      );
      expect(
        VitaMediaCatalogue.isValidArchiveTrailerMatch(
          'Quick Look: Dungeon Hunter Alliance',
          'Dungeon Hunter Alliance',
        ),
        isFalse,
      );
      expect(
        VitaMediaCatalogue.isValidArchiveTrailerMatch(
          'Dungeon Hunter Alliance Glitch',
          'Dungeon Hunter Alliance',
        ),
        isFalse,
      );
      expect(
        VitaMediaCatalogue.isValidArchiveTrailerMatch(
          'Tearaway on PS4 Trailer',
          'Tearaway',
        ),
        isFalse,
      );
      expect(
        VitaMediaCatalogue.isValidArchiveTrailerMatch(
          'Uncharted Golden Abyss Bounty Farming Guide',
          'Uncharted: Golden Abyss',
        ),
        isFalse,
      );
    });

    test('Internet Archive picks compact H.264 MP4 trailer and ignores oversized videos', () async {
      VitaMediaCatalogue.clientOverride = MockClient((request) async {
        final u = request.url;
        if (u.host == VitaMediaCatalogue.psnHost) {
          return http.Response(jsonEncode({'links': []}), 200);
        }
        if (u.host == VitaMediaCatalogue.archiveHost && u.path == '/advancedsearch.php') {
          return http.Response(
            jsonEncode({
              'response': {
                'docs': [
                  {
                    'identifier': 'longplay-item',
                    'title': 'Killzone Mercenary Walkthrough Gameplay',
                    'item_size': 900000000,
                  },
                  {
                    'identifier': 'g4tv.com-video61856',
                    'title': 'g4tv.com-video61856: Killzone Mercenary Gameplay Trailer',
                    'item_size': 22000000,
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
                  'name': 'huge_uncompressed.mp4',
                  'size': '95000000',
                  'length': '80.0',
                  'format': 'h.264',
                },
                {
                  'name': 'tr_killzone_mercenary_gameplay.mp4',
                  'size': '8167234',
                  'length': '80.98',
                  'width': '640',
                  'height': '480',
                  'format': 'h.264',
                },
              ],
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      });

      final info = await VitaMediaCatalogue.gameInfo(
        title: 'Killzone: Mercenary',
        language: 'fr',
        neededMediaTypes: const {'video'},
      );
      expect(info, isNotNull);
      final medias = (info!['medias'] as List).cast<Map<String, dynamic>>();
      expect(medias, hasLength(1));
      expect(
        medias.single['url'],
        'https://archive.org/download/g4tv.com-video61856/tr_killzone_mercenary_gameplay.mp4',
      );
    });
  });
}
