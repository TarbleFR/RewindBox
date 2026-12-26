import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/services/emulator_memory_cleanup.dart';
import 'package:neostation/services/game/game_session_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    EmulatorMemoryCleanup.debugOnRelease = null;
  });

  test('releaseFrontendCaches clears imageCache and notifies stage', () {
    final stages = <String>[];
    EmulatorMemoryCleanup.debugOnRelease = stages.add;

    final imageCache = PaintingBinding.instance.imageCache;
    expect(imageCache.currentSize, 0);

    EmulatorMemoryCleanup.releaseFrontendCaches(stage: 'unit_test');

    expect(stages, <String>['unit_test']);
    expect(imageCache.currentSize, 0);
    expect(imageCache.liveImageCount, 0);
  });

  test('GameSessionManager triggers frontend cache cleanup on cancel and end', () async {
    final stages = <String>[];
    EmulatorMemoryCleanup.debugOnRelease = stages.add;

    final system = SystemModel(
      id: 'n3ds',
      folderName: 'n3ds',
      realName: 'Nintendo 3DS',
      iconImage: '',
      color: '',
    );
    const game = GameModel(
      romname: 'test.3ds',
      realname: 'Test Game',
      name: 'Test Game',
      year: '',
      developer: '',
      publisher: '',
      genre: '',
      players: '',
      rating: 0,
      romPath: '/tmp/test.3ds',
      systemId: 'n3ds',
    );

    GameSessionManager.registerGameLaunch(system, game, 'ios_azahar_metal_internal');
    GameSessionManager.cancelGameLaunch();
    expect(stages, <String>['after_launch_cancel']);

    GameSessionManager.registerGameLaunch(system, game, 'ios_azahar_metal_internal');
    await GameSessionManager.endGameSession();
    expect(stages, <String>['after_launch_cancel', 'after_session_end']);
  });
}
