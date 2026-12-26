import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/memory_safety_locale.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/services/emulator_memory_cleanup.dart';
import 'package:neostation/services/game/game_session_manager.dart';
import 'package:rewind_translation/rewind_translation.dart';

HostProcessMemorySnapshot _snap({
  required int footprintMiB,
  required int availableMiB,
  int compressedMiB = 0,
  int physicalMiB = 8192,
}) =>
    HostProcessMemorySnapshot(
      footprintBytes: footprintMiB * 1024 * 1024,
      residentBytes: footprintMiB * 1024 * 1024,
      compressedBytes: compressedMiB * 1024 * 1024,
      availableBytes: availableMiB * 1024 * 1024,
      physicalMemoryBytes: physicalMiB * 1024 * 1024,
      mallocReliefBytes: 0,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    EmulatorMemoryCleanup.resetForTesting();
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

  group('Pre-launch memory safety assessment', () {
    test('returns ok on clean and warm baselines on 8 GiB iPhone', () {
      for (final mb in <int>[414, 950, 1800]) {
        expect(
          EmulatorMemoryCleanup.assess(
            _snap(footprintMiB: mb, availableMiB: 5000),
            systemFolderName: 'n3ds',
          ).risk,
          PreLaunchMemoryRisk.ok,
          reason: '$mb MiB should be safe',
        );
      }
    });

    test('flags IPA 977 pid=5170 residual memory before n3ds and ps3', () {
      expect(
        EmulatorMemoryCleanup.assess(
          _snap(footprintMiB: 3458, availableMiB: 3198, compressedMiB: 1291),
          systemFolderName: 'n3ds',
        ).risk,
        PreLaunchMemoryRisk.highResidualMemory,
      );
      expect(
        EmulatorMemoryCleanup.assess(
          _snap(footprintMiB: 3448, availableMiB: 3208, compressedMiB: 1591),
          systemFolderName: 'ps3',
        ).risk,
        PreLaunchMemoryRisk.highResidualMemory,
      );
    });

    test('applies tighter headroom threshold to heavy systems than light systems', () {
      expect(
        EmulatorMemoryCleanup.assess(
          _snap(footprintMiB: 1200, availableMiB: 1200),
          systemFolderName: 'n3ds',
        ).risk,
        PreLaunchMemoryRisk.lowHeadroom,
      );
      expect(
        EmulatorMemoryCleanup.assess(
          _snap(footprintMiB: 1200, availableMiB: 1200),
          systemFolderName: 'snes',
        ).risk,
        PreLaunchMemoryRisk.ok,
      );
      expect(
        EmulatorMemoryCleanup.assess(
          _snap(footprintMiB: 1200, availableMiB: 800),
          systemFolderName: 'snes',
        ).risk,
        PreLaunchMemoryRisk.lowHeadroom,
      );
    });
  });

  group('confirmPreLaunchMemorySafety dialog', () {
    Future<BuildContext> pumpHost(WidgetTester tester, Locale locale) async {
      late BuildContext captured;
      await tester.pumpWidget(
        MaterialApp(
          locale: locale,
          home: Builder(
            builder: (context) {
              captured = context;
              return const Scaffold(body: SizedBox.shrink());
            },
          ),
        ),
      );
      return captured;
    }

    testWidgets('warns on high residual memory and respects cancel vs override', (tester) async {
      EmulatorMemoryCleanup.debugForceIosOverride = true;
      EmulatorMemoryCleanup.debugSnapshotProvider = ({bool relieve = true}) async =>
          _snap(footprintMiB: 3458, availableMiB: 3198, compressedMiB: 1291);

      final ctx = await pumpHost(tester, const Locale('fr'));

      final cancelFuture = EmulatorMemoryCleanup.confirmPreLaunchMemorySafety(
        ctx,
        systemFolderName: 'n3ds',
      );
      await tester.pumpAndSettle();
      expect(find.text('Mémoire résiduelle élevée'), findsOneWidget);
      await tester.tap(find.text('Annuler (recommandé)'));
      await tester.pumpAndSettle();
      expect(await cancelFuture, isFalse);

      final launchFuture = EmulatorMemoryCleanup.confirmPreLaunchMemorySafety(
        ctx,
        systemFolderName: 'n3ds',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lancer quand même'));
      await tester.pumpAndSettle();
      expect(await launchFuture, isTrue);
    });

    testWidgets('warns when a previous engine is quarantined', (tester) async {
      EmulatorMemoryCleanup.debugForceIosOverride = true;
      EmulatorMemoryCleanup.markEngineQuarantined('xbox360');

      final ctx = await pumpHost(tester, const Locale('en'));
      final future = EmulatorMemoryCleanup.confirmPreLaunchMemorySafety(
        ctx,
        systemFolderName: 'n3ds',
      );
      await tester.pumpAndSettle();
      expect(find.text('Restart recommended'), findsOneWidget);
      await tester.tap(find.text('Cancel (recommended)'));
      await tester.pumpAndSettle();
      expect(await future, isFalse);
    });
  });

  group('MemorySafetyLocale', () {
    const expectedKeys = <String>{
      'highMemoryTitle',
      'highMemoryBody',
      'quarantinedTitle',
      'quarantinedBody',
      'cancelRecommended',
      'launchAnyway',
    };
    const forbiddenNames = <String>[
      'MeloNX',
      'S2Arm',
      'Xenia',
      'Azahar',
      'RPCS3',
      'Beetle',
      'DeSmuME',
    ];

    test('covers all 12 locales with identical keys, placeholders, and no engine codenames', () {
      expect(MemorySafetyLocale.values.length, 12);
      for (final entry in MemorySafetyLocale.values.entries) {
        expect(entry.value.keys.toSet(), expectedKeys, reason: entry.key);
        for (final pair in entry.value.entries) {
          expect(pair.value.trim().isNotEmpty, isTrue, reason: '${entry.key}.${pair.key}');
          for (final codename in forbiddenNames) {
            expect(
              pair.value.contains(codename),
              isFalse,
              reason: '${entry.key}.${pair.key} leaked $codename',
            );
          }
        }
        expect(entry.value['highMemoryBody'], contains('{usedGb}'), reason: entry.key);
        expect(entry.value['highMemoryBody'], contains('{availGb}'), reason: entry.key);
      }
      expect(
        MemorySafetyLocale.codeOf(const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant')),
        'zh_Hant',
      );
      expect(MemorySafetyLocale.codeOf(const Locale('zh', 'TW')), 'zh_Hant');
    });
  });
}
