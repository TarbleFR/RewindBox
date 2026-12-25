import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/enhancements/adapters/dolphin_enhancement_adapter.dart';
import 'package:neostation/services/enhancements/enhancement_models.dart';
import 'package:neostation/services/enhancements/enhancement_origin.dart';
import 'package:neostation/services/enhancements/enhancement_service.dart';
import 'package:neostation/services/enhancements/enhancement_store.dart';
import 'package:path/path.dart' as path;

import 'enhancement_test_support.dart';

/// Viewtiful Joe 2 (USA): its Sys/GameSettings lists a Gecko 16:9 code.
const _gameId = 'G2VE08';

void main() {
  late Directory temp;
  late Directory user;
  late EnhancementService service;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('enh-dolphin-');
    user = Directory(path.join(temp.path, 'User'))..createSync();
    service = EnhancementService(
      catalog: repositoryCatalog(Directory(path.join(temp.path, 'cache'))),
      store: EnhancementStore(root: () async => Directory(path.join(temp.path, 'store'))),
      adapters: [
        DolphinEnhancementAdapter(
          userDirectory: () async => user,
          nativeIdentity: (gamePath, system) async => {'system': system, 'gameId': _gameId, 'region': 'USA'},
        ),
      ],
      texturesSupported: (_) => true,
    );
  });
  tearDown(() => temp.deleteSync(recursive: true));

  File local() => File(path.join(user.path, 'GameSettings', '$_gameId.ini'));
  File config() => File(path.join(user.path, 'Config', 'Dolphin.ini'));

  test('the disc revision is read from plain and RVZ headers', () async {
    final iso = File(path.join(temp.path, 'game.iso'))
      ..writeAsBytesSync(Uint8List.fromList([..._gameId.codeUnits, 0, 2, ...List.filled(32, 0)]));
    expect(await DolphinEnhancementAdapter.discRevision(iso.path, _gameId), 2);
    final rvz = File(path.join(temp.path, 'game.rvz'))
      ..writeAsBytesSync(Uint8List.fromList([...List.filled(0x58, 0), ..._gameId.codeUnits, 0, 1]));
    expect(await DolphinEnhancementAdapter.discRevision(rvz.path, _gameId), 1);
    expect(await DolphinEnhancementAdapter.discRevision(iso.path, 'GZLE01'), isNull, reason: 'header of another game');
    expect(await DolphinEnhancementAdapter.discRevision(path.join(temp.path, 'game.gcz'), _gameId), isNull);
  });

  test('a Gecko widescreen code is enabled by name with the cheat switch', () async {
    final rom = File(path.join(temp.path, 'vj2.rvz'))..writeAsBytesSync([0]);
    final game = testGame(name: 'Viewtiful Joe 2', romPath: rom.path);
    var view = await service.open(game, 'gc', download: true);
    final widescreen = view.items.firstWhere((item) => item.name == '16:9 Widescreen');
    expect(widescreen.category, EnhancementCategory.ultrawide);
    expect(widescreen.status, EnhancementStatus.installed, reason: 'the body ships with the engine');
    view = await service.setActive(game, 'gc', view, widescreen, true);
    expect(local().readAsStringSync(), '[Gecko_Enabled]\n\$16:9 Widescreen\n');
    expect(config().readAsStringSync(), contains('EnableCheats = True'));
    expect(view.items.firstWhere((i) => i.id == widescreen.id).status, EnhancementStatus.active);

    await service.restore(view.identity.storeKey);
    expect(local().existsSync(), isFalse);
  });

  test('a code the engine does not ship is written with its body, then removed', () async {
    final upstream = EnhancementService(
      catalog: repositoryCatalog(Directory(path.join(temp.path, 'cache'))),
      store: EnhancementStore(root: () async => Directory(path.join(temp.path, 'store'))),
      adapters: [
        DolphinEnhancementAdapter(
          userDirectory: () async => user,
          nativeIdentity: (gamePath, system) async => {'system': system, 'gameId': 'GF7E01'},
        ),
      ],
      texturesSupported: (_) => false,
    );
    final rom = File(path.join(temp.path, 'fzero.iso'))..writeAsBytesSync([0]);
    final game = testGame(name: 'F-Zero GX', romPath: rom.path);
    var view = await upstream.open(game, 'gc', download: true);
    final fps = view.items.firstWhere((item) => item.name == '60 FPS');
    expect(fps.status, EnhancementStatus.available, reason: 'the body is written only when on');
    expect(fps.sourceId, 'dolphin-upstream');
    view = await upstream.setActive(game, 'gc', view, fps, true);
    final ini = File(path.join(user.path, 'GameSettings', 'GF7E01.ini')).readAsStringSync();
    expect(ini, contains('[Gecko]\n\$60 FPS'));
    expect(RegExp(r'^[0-9A-F]{8} [0-9A-F]{8}$', multiLine: true).hasMatch(ini), isTrue);
    expect(ini, contains('[Gecko_Enabled]\n\$60 FPS'));

    view = await upstream.setActive(game, 'gc', view, view.items.firstWhere((i) => i.id == fps.id), false);
    expect(File(path.join(user.path, 'GameSettings', 'GF7E01.ini')).existsSync(), isFalse,
        reason: 'the file RewindBox created holds nothing else');
  });

  test('a code disabled in-game is lifted, then put back on restore', () async {
    final revision = File(path.join(user.path, 'GameSettings', '${_gameId}r0.ini'))
      ..createSync(recursive: true)
      ..writeAsStringSync('[Gecko_Disabled]\n\$16:9 Widescreen\n[Gecko_Enabled]\n\$Mine\n');
    final rom = File(path.join(temp.path, 'vj2.iso'))..writeAsBytesSync([0]);
    final game = testGame(name: 'Viewtiful Joe 2', romPath: rom.path);
    var view = await service.open(game, 'gc', download: true);
    final widescreen = view.items.firstWhere((item) => item.name == '16:9 Widescreen');
    expect(widescreen.status, EnhancementStatus.installed);
    view = await service.setActive(game, 'gc', view, widescreen, true);
    expect(revision.readAsStringSync(), isNot(contains('\$16:9 Widescreen')));
    expect(revision.readAsStringSync(), contains('\$Mine'));
    await service.restore(view.identity.storeKey);
    expect(revision.readAsStringSync(), contains('[Gecko_Disabled]\n\$16:9 Widescreen'));
  });

  test("the catalogue's flags reach the item for the page's warnings", () async {
    final fixture = EnhancementService(
      catalog: fixtureCatalog(Directory(path.join(temp.path, 'fixture')), {
        'dolphin': {
          'GGTE01': {
            'title': 'Chibi-Robo!',
            'defaults': <String, dynamic>{},
            'entries': [
              {
                'id': 'experimental-60fps',
                'cat': 'fps',
                'name': 'Experimental 60fps',
                'label': 'Experimental 60fps [Minty Meeo]',
                'kind': 'gecko',
                'source': 'dolphin-gamesettings',
                'group': '',
                'flags': ['experimental'],
              },
              {
                'id': 'widescreen',
                'cat': 'ultrawide',
                'name': '16:9 Widescreen',
                'label': '16:9 Widescreen',
                'kind': 'gecko',
                'source': 'dolphin-gamesettings',
                'group': '',
              },
            ],
          },
        },
      }),
      store: EnhancementStore(root: () async => Directory(path.join(temp.path, 'store'))),
      adapters: [
        DolphinEnhancementAdapter(
          userDirectory: () async => user,
          nativeIdentity: (gamePath, system) async => {'system': system, 'gameId': 'GGTE01'},
        ),
      ],
      texturesSupported: (_) => false,
    );
    final rom = File(path.join(temp.path, 'chibi.iso'))..writeAsBytesSync([0]);
    final view = await fixture.open(testGame(name: 'Chibi-Robo!', romPath: rom.path), 'gc', download: true);
    final fps = view.items.firstWhere((item) => item.name == 'Experimental 60fps');
    expect(fps.payload['flags'], ['experimental']);
    expect(fps.payload['kind'], 'gecko');
    expect(view.items.firstWhere((item) => item.name == '16:9 Widescreen').payload.containsKey('flags'), isFalse);
  });

  test('Format 5 origin byte-range Dolphin code resolves, applies, and restores cleanly', () async {
    const rawOriginText = 'SOUE01\nThe Legend of Zelda: Skyward Sword\n\nNo Black Bars [Anarion]\n04123456 60000000\n0412345A 60000000\n';
    final originBytes = Uint8List.fromList(utf8.encode(rawOriginText));
    final start = rawOriginText.indexOf('04123456');
    final end = rawOriginText.length - 1;
    final record = {
      'title': 'Skyward Sword',
      'defaults': <String, dynamic>{},
      'origin': [
        {
          'source': 'geckoarchive-dolphin',
          'path': 'codes/SOUE01.txt',
          'size': originBytes.length,
          'sha256': sha256.convert(originBytes).toString(),
        },
      ],
      'entries': [
        {
          'id': 'dolphin-origin-test',
          'cat': 'ultrawide',
          'kind': 'gecko',
          'name': 'No Black Bars',
          'label': 'No Black Bars [Anarion]',
          'lines': 2,
          'body': [0, start, end],
          'notes': '',
          'group': '',
          'source': 'geckoarchive-dolphin',
        },
      ],
    };
    final resolved = EnhancementOrigin.resolve(EnhancementEngine.dolphin, record, [originBytes]);
    final entries = resolved['entries'] as List;
    expect((entries.first as Map)['body'], ['04123456 60000000', '0412345A 60000000']);

    final stripped = EnhancementOrigin.withoutOrigin(EnhancementEngine.dolphin, record)!;
    expect(stripped['entries'], isEmpty);

    final fixture = EnhancementService(
      catalog: fixtureCatalog(
        Directory(path.join(temp.path, 'origin-fixture')),
        {
          'dolphin': {'SOUE01': record},
        },
        sources: [
          {
            'id': 'geckoarchive-dolphin',
            'name': 'SpaceXCheeseWheel/GeckoArchive',
            'url': 'https://github.com/SpaceXCheeseWheel/GeckoArchive',
            'license': 'None',
            'revision': '0123456789012345678901234567890123456789',
            'origin': 'https://raw.githubusercontent.com/SpaceXCheeseWheel/GeckoArchive/0123456789012345678901234567890123456789/',
            'engines': ['dolphin'],
          },
        ],
        origins: {
          'https://raw.githubusercontent.com/SpaceXCheeseWheel/GeckoArchive/0123456789012345678901234567890123456789/codes/SOUE01.txt': originBytes,
        },
      ),
      store: EnhancementStore(root: () async => Directory(path.join(temp.path, 'origin-store'))),
      adapters: [
        DolphinEnhancementAdapter(
          userDirectory: () async => user,
          nativeIdentity: (gamePath, system) async => {'system': system, 'gameId': 'SOUE01'},
        ),
      ],
      texturesSupported: (_) => false,
    );
    final rom = File(path.join(temp.path, 'ss.wbfs'))..writeAsBytesSync([0]);
    final game = testGame(name: 'Skyward Sword', romPath: rom.path);
    var view = await fixture.open(game, 'wii', download: true);
    final item = view.items.firstWhere((e) => e.id == 'dolphin-origin-test');
    expect(item.status, EnhancementStatus.available);
    view = await fixture.setActive(game, 'wii', view, item, true);
    final ini = File(path.join(user.path, 'GameSettings', 'SOUE01.ini')).readAsStringSync();
    expect(ini, contains('04123456 60000000\n0412345A 60000000'));
    await fixture.restore(view.identity.storeKey);
    expect(File(path.join(user.path, 'GameSettings', 'SOUE01.ini')).existsSync(), isFalse);
  });
}
