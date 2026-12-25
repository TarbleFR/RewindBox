import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/services/enhancements/adapters/melonx_enhancement_adapter.dart';
import 'package:neostation/services/melonx_internal_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tempDir;
  final savedDurable = MelonxInternalService.durableGraphicsFile;
  final savedRefresh = MelonxInternalService.engineRefresh;
  final savedTakesRefresh = MelonxInternalService.engineTakesRefresh;
  const game = '/var/mobile/Containers/Data/Application/A/Documents/MeloNX/roms/switch/Test.nsp';
  const titleId = '0100f7e00c70e000';

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('melonx_in_game_menu_');
    MelonxInternalService.durableGraphicsFile = () async => File(p.join(tempDir.path, 'rewindbox-graphics.json'));
    MelonxEnhancementAdapter.clearKnownReleases();
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    MelonxInternalService.durableGraphicsFile = savedDurable;
    MelonxInternalService.engineRefresh = savedRefresh;
    MelonxInternalService.engineTakesRefresh = savedTakesRefresh;
    MelonxEnhancementAdapter.clearKnownReleases();
    tempDir.deleteSync(recursive: true);
  });

  test('targetFps maps to vsyncFps on launch only when no FPS code overrides it', () async {
    await MelonxInternalService.saveGraphics(game, {'targetFps': 40, 'resolution': 1.0});
    MelonxInternalService.engineRefresh = (_) async => null;
    MelonxInternalService.engineTakesRefresh = () async => true;

    expect(await MelonxInternalService.graphicsForGame(game, forLaunch: true), {
      'targetFps': 40,
      'resolution': 1.0,
      'vsyncFps': 40,
    });
    expect(await MelonxInternalService.graphicsForGame(game), {
      'targetFps': 40,
      'resolution': 1.0,
    });

    // Active FPS code still takes precedence over manual targetFps.
    MelonxInternalService.engineRefresh = (_) async => 60;
    expect(await MelonxInternalService.graphicsForGame(game, forLaunch: true), {
      'targetFps': 40,
      'resolution': 1.0,
      'vsyncFps': 60,
    });

    // Engines without vsyncFps support never receive the key.
    MelonxInternalService.engineRefresh = (_) async => null;
    MelonxInternalService.engineTakesRefresh = () async => false;
    expect(await MelonxInternalService.graphicsForGame(game, forLaunch: true), {
      'targetFps': 40,
      'resolution': 1.0,
    });
  });

  test('inGameModsList and inGameModsToggle toggle local mods and hide RewindBox folder', () async {
    final modDir = Directory(p.join(tempDir.path, 'mods', 'contents', titleId, 'TexturePack', 'romfs'));
    final ownDir = Directory(p.join(tempDir.path, 'mods', 'contents', titleId, 'RewindBox', 'cheats'));
    modDir.createSync(recursive: true);
    ownDir.createSync(recursive: true);

    final initial = await MelonxInternalService.handleInGameMenuCall(
      'inGameModsList',
      {'titleId': titleId},
      root: () async => tempDir,
    );
    expect(initial['ok'], isTrue);
    final list = initial['mods'] as List;
    expect(list.length, 1);
    expect(list.first['name'], 'TexturePack');
    expect(list.first['enabled'], isTrue);
    expect(list.first['romfs'], isTrue);

    final disabled = await MelonxInternalService.handleInGameMenuCall(
      'inGameModsToggle',
      {'titleId': titleId, 'name': 'TexturePack', 'enabled': false},
      root: () async => tempDir,
    );
    expect(disabled['ok'], isTrue);
    expect((disabled['mods'] as List).first['enabled'], isFalse);

    final reenabled = await MelonxInternalService.handleInGameMenuCall(
      'inGameModsToggle',
      {'titleId': titleId, 'name': 'TexturePack', 'enabled': true},
      root: () async => tempDir,
    );
    expect(reenabled['ok'], isTrue);
    expect((reenabled['mods'] as List).first['enabled'], isTrue);
  });

  test('MelonxEnhancementAdapter reuses cached Build ID when metadata is busy during active session', () async {
    var busy = false;
    final adapter = MelonxEnhancementAdapter(
      root: () async => tempDir,
      metadata: (_) async {
        if (busy) throw StateError('busy');
        return {
          'titleId': titleId,
          'buildId': 'ABCDEF0123456789',
          'version': '1.2.3',
          'title': 'Test Game',
        };
      },
      inspectUpdate: (_, _) async => const {},
      refreshSupported: () async => true,
    );
    final model = const GameModel(
      romname: 'Test.nsp',
      realname: 'Test Game',
      name: 'Test Game',
      year: '',
      developer: '',
      publisher: '',
      genre: '',
      players: '',
      rating: 0,
      romPath: game,
      titleId: titleId,
    );

    final first = await adapter.identify(model, 'switch');
    expect(first.key, titleId.toUpperCase());
    expect(first.version, '1.2.3');

    busy = true;
    final adapterInGame = MelonxEnhancementAdapter(
      root: () async => tempDir,
      metadata: (_) async => throw StateError('busy'),
      inspectUpdate: (_, _) async => throw StateError('busy'),
      refreshSupported: () async => true,
    );
    final second = await adapterInGame.identify(model, 'switch');
    expect(second.key, titleId.toUpperCase());
    expect(second.version, '1.2.3');

    final items = adapterInGame.items(
      second,
      {
        'entries': [
          {
            'id': 'fps60',
            'name': '60 FPS',
            'cat': 'fps',
            'builds': {
              'ABCDEF0123456789': ['04000000'],
            },
          },
          {
            'id': 'fps120',
            'name': '120 FPS',
            'cat': 'fps',
            'builds': {
              '1111222233334444': ['04000000'],
            },
          },
        ],
      },
      null,
    );
    expect(items.firstWhere((e) => e.id == 'fps60').canActivate, isTrue);
    expect(items.firstWhere((e) => e.id == 'fps120').canActivate, isFalse);
  });
}
