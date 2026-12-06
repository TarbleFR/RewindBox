// Playlists browsed by touch and in the carousel (maintainer's screen
// recording and log of the DS playlist, 6 December 2026: no gamepad, the
// screen froze 70-120 ms at each game in the middle of the list's scroll).
//
// - A tap on a row takes the same path as a gamepad step: the highlight and
//   the scroll follow at once, the art and the rest of the game once the
//   selection rests (a tap loaded everything at once before).
// - A page of the carousel rebuilds nothing of the screen around it (each
//   page rebuilt the whole screen several times and read the database).
// - Once the selection rests on a game that has one, its gameplay video plays
//   behind the carousel, and fades out when the selection moves.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
// Test the actual filesystem boundary without an iOS container.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/config_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/providers/neo_assets_provider.dart';
import 'package:neostation/providers/retro_achievements_provider.dart';
import 'package:neostation/providers/scraping_provider.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/providers/sqlite_database_provider.dart';
import 'package:neostation/providers/theme_provider.dart';
import 'package:neostation/providers/system_background_provider.dart';
import 'package:neostation/screens/game_screen/my_games_carousel.dart';
import 'package:neostation/screens/game_screen/my_games_list.dart';
import 'package:neostation/services/carousel_video_background.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/themes/app_themes.dart';
import 'package:neostation/widgets/carousel_video_backdrop.dart';
import 'package:neostation/widgets/liquid_motion_clock.dart';

import 'database_test_helper.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

class _Config extends SqliteConfigProvider {
  _Config(this.mode);
  final String mode;
  @override
  ConfigModel get config => ConfigModel.empty.copyWith(gameViewMode: mode);
}

/// Scraped media under the test's temporary folder.
class _Files extends FileProvider {
  _Files(this.root);
  final String root;

  static String _base(String rom) => p.basenameWithoutExtension(rom);

  @override
  bool get isInitialized => true;
  @override
  String getMediaDirectoryPath() => p.join(root, 'media');
  @override
  String getMediaPath(
    String systemFolderName,
    String imageType,
    String romName,
    String extension,
  ) => p.join(root, 'media', systemFolderName, imageType, '${_base(romName)}.$extension');
  @override
  String getVideoPath(String systemFolderName, String romName) =>
      p.join(root, 'media', systemFolderName, 'videos', '${_base(romName)}.mp4');
  @override
  String getScreenshotPath(String systemFolderName, String romName) =>
      p.join(root, 'media', systemFolderName, 'screenshots', '${_base(romName)}.png');
  @override
  String? getEsdeVideoPath(String systemFolderName, String romName) => null;
  @override
  List<String> getEsdeMediaCandidates(
    String systemFolderName,
    String imageType,
    String romName,
  ) => const [];
  @override
  Future<bool> fileExists(String filePath) async => File(filePath).existsSync();
}

/// Players that initialize at once with a 640x480 picture.
class _Videos extends VideoPlayerPlatform {
  int _next = 0;
  final Map<int, StreamController<VideoEvent>> _events = {};
  final Set<int> live = {};
  int created = 0;

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final id = ++_next;
    created++;
    live.add(id);
    _events[id] = StreamController<VideoEvent>();
    scheduleMicrotask(() {
      _events[id]?.add(VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(seconds: 30),
        size: const Size(640, 480),
      ));
    });
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _events[playerId]!.stream;

  @override
  Future<void> dispose(int playerId) async {
    live.remove(playerId);
    await _events.remove(playerId)?.close();
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> play(int playerId) async {}
  @override
  Future<void> pause(int playerId) async {}
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> seekTo(int playerId, Duration position) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;
  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}
  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      ColoredBox(key: ValueKey('video-${options.playerId}'), color: Colors.green);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late ThemeProvider theme;
  late Directory temp;
  late DatabaseTestHelper database;
  late PathProviderPlatform previousPaths;
  late VideoPlayerPlatform previousVideos;
  late _Videos videos;
  const system = SystemModel(
    id: 'nds',
    folderName: 'nds',
    realName: 'Nintendo DS',
    shortName: 'DS',
    iconImage: '',
    color: '#888888',
  );
  const roms = [
    '/library/nds/Harvest Moon DS.nds',
    '/library/nds/Hidden Mysteries.nds',
    '/library/nds/Hot Wheels.nds',
    '/library/nds/Iron Man.nds',
  ];

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('fr', AppLocale.fr)],
      initLanguageCode: 'fr',
    );
    theme = await ThemeProvider.create();
  });
  tearDownAll(() => theme.dispose());
  setUp(() async {
    database = DatabaseTestHelper();
    final db = await database.setUp();
    await db.insert('app_systems', {
      'id': 'nds',
      'folder_name': 'nds',
      'real_name': 'Nintendo DS',
    });
    final configColumns = (await db.rawQuery(
      'PRAGMA table_info(user_config)',
    )).map((row) => row['name']).toSet();
    for (final column in [
      'game_grid_columns',
      'legend_hidden',
      'game_details_tab',
      'hide_tab_achievements',
      'hide_tab_scraper',
      'hide_tab_search',
      'game_carousel_card_style',
      'dock_apps',
      'dock_enabled',
      'dock_slot_count',
      'now_playing_dim_delay',
      'now_playing_dim_level',
      'fanart_dim_level',
      'esde_folder_path',
    ]) {
      if (!configColumns.contains(column)) {
        await db.execute('ALTER TABLE user_config ADD COLUMN "$column" TEXT');
      }
    }
    await db.insert('app_system_extensions', {
      'system_id': 'nds',
      'extension': 'nds',
    });
    for (final rom in roms) {
      await db.insert('user_roms', {
        'filename': rom.split('/').last,
        'rom_path': rom,
        'app_system_id': 'nds',
      });
    }
    temp = await Directory.systemTemp.createTemp('rewindbox-playlist-touch-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(temp.path);
    previousVideos = VideoPlayerPlatform.instance;
    videos = _Videos();
    VideoPlayerPlatform.instance = videos;
    CarouselVideoBackground.debugReset();
    LiquidMotionClock.instance.lowPower = true;
    SfxService().setEnabled(false);
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/gamepads'),
      (_) async => [],
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('neostation/neoplay/events'),
      (_) async => null,
    );
  });
  tearDown(() async {
    PathProviderPlatform.instance = previousPaths;
    VideoPlayerPlatform.instance = previousVideos;
    CarouselVideoBackground.debugReset();
    LiquidMotionClock.instance.lowPower = false;
    SfxService().setEnabled(true);
    await database.tearDown();
    await temp.delete(recursive: true);
  });

  Future<void> settleIO(WidgetTester tester, {int rounds = 60}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> open(WidgetTester tester, {required String mode}) async {
    // The test font (Ahem) draws every glyph as a full square: the footer's
    // Play label overflows its row here, never with the app's fonts.
    final previousOnError = FlutterError.onError;
    FlutterError.onError = (details) {
      if (details.exceptionAsString().contains('RenderFlex overflowed')) return;
      previousOnError?.call(details);
    };
    addTearDown(() => FlutterError.onError = previousOnError);
    tester.view.physicalSize = const Size(956, 440);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.binding.setSurfaceSize(const Size(956, 440));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ScreenUtilInit(
        designSize: const Size(640, 480),
        minTextAdapt: true,
        splitScreenMode: true,
        builder: (_, _) => MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: theme),
            ChangeNotifierProvider<SqliteConfigProvider>(
              create: (_) => _Config(mode),
            ),
            ChangeNotifierProvider(create: (_) => SqliteDatabaseProvider()),
            ChangeNotifierProvider(create: (_) => ScrapingProvider()),
            ChangeNotifierProvider(create: (_) => RetroAchievementsProvider()),
            ChangeNotifierProvider(create: (_) => NeoAssetsProvider()),
            ChangeNotifierProvider(create: (_) => SystemBackgroundProvider()),
          ],
          child: MaterialApp(
            theme: AppThemes.darkTheme,
            locale: const Locale('fr'),
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: SystemGamesList(system: system, fileProvider: _Files(temp.path)),
          ),
        ),
      ),
    );
    await tester.pump();
    await settleIO(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settleIO(tester, rounds: 10);
  }

  List<String> allArt(WidgetTester tester) => [
        for (final element in find
            .byWidgetPredicate(
              (w) =>
                  w.key is ValueKey<String> &&
                  (w.key! as ValueKey<String>).value.startsWith('list_fanart_'),
            )
            .evaluate())
          (element.widget.key! as ValueKey<String>).value,
      ];

  /// The row of [name] in the list (the details panel shows only the
  /// selected game).
  Finder row(String name) => find.textContaining(name).first;

  testWidgets(
    'a tap on a row moves the highlight at once, the art and the rest come once the selection rests',
    (tester) async {
      await open(tester, mode: 'list');
      expect(allArt(tester).single, contains(roms[0]));

      // Two taps, 120 ms apart, as a thumb runs down the list.
      await tester.tap(row('Hidden Mysteries'));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 104));
      await tester.tap(row('Hot Wheels'));
      await tester.pump(const Duration(milliseconds: 16));

      // The art is still the one of the game left, alone, during the moves.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        expect(allArt(tester).every((k) => k.contains(roms[0])), isTrue,
            reason: 'art ${allArt(tester)} after ${(i + 1) * 20} ms');
      }

      // Once the selection rests, the art of the selected game comes; the game
      // passed over was never loaded.
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 600));
      expect(allArt(tester).last, contains(roms[2]));
      expect(allArt(tester).any((k) => k.contains(roms[1])), isFalse);
      await close(tester);
    },
  );

  testWidgets(
    'a page of the carousel rebuilds nothing of the screen around it',
    (tester) async {
      await open(tester, mode: 'carousel');
      final before = tester.widget<GamesCarousel>(find.byType(GamesCarousel));
      expect(before.selectedIndex, 0);

      // A tap on the next box brings it to the middle (at once in Low Power
      // Mode); the screen follows the selection without rebuilding.
      await tester.tap(find.byKey(const ValueKey('Hidden Mysteries.nds')));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      expect(
        identical(tester.widget<GamesCarousel>(find.byType(GamesCarousel)), before),
        isTrue,
        reason: 'the screen around the carousel was rebuilt by the move',
      );
      // Nor once the selection rests (the details panel is the list's).
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        identical(tester.widget<GamesCarousel>(find.byType(GamesCarousel)), before),
        isTrue,
      );
      await close(tester);
    },
  );

  testWidgets(
    'the gameplay video plays behind the carousel once the selection rests, and fades out when it moves',
    (tester) async {
      // The first game has a video.
      final video = File(p.join(temp.path, 'media', 'nds', 'videos', 'Harvest Moon DS.mp4'));
      // Synchronous: real I/O never completes in the test's fake time.
      video.parent.createSync(recursive: true);
      video.writeAsBytesSync(const [0, 0, 0, 24]);

      await open(tester, mode: 'carousel');
      // Motion allowed (outside Low Power Mode) from here on.
      LiquidMotionClock.instance.lowPower = false;
      expect(find.byType(VideoPlayer), findsNothing);

      // Nothing while the selection is fresh; the video comes after the delay.
      await tester.tap(find.byKey(const ValueKey('Hidden Mysteries.nds')));
      await tester.pump(const Duration(milliseconds: 16));
      await settleIO(tester, rounds: 10);
      await tester.tap(find.byKey(const ValueKey('Harvest Moon DS.nds')));
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byType(VideoPlayer), findsNothing);
      await tester.pump(const Duration(milliseconds: 400));
      await settleIO(tester, rounds: 40);
      expect(find.byType(VideoPlayer), findsOneWidget,
          reason: 'the video of the game the selection rests on');
      expect(find.descendant(
        of: find.byType(CarouselVideoBackdrop),
        matching: find.byType(VideoPlayer),
      ), findsOneWidget);
      expect(videos.live, hasLength(1));

      // The selection moves: the picture fades out, then the player goes.
      await tester.tap(find.byKey(const ValueKey('Hidden Mysteries.nds')));
      await tester.pump(const Duration(milliseconds: 16));
      await settleIO(tester, rounds: 12);
      expect(find.byType(VideoPlayer), findsNothing);
      expect(videos.live, isEmpty);
      await close(tester);
    },
  );

  testWidgets(
    'no video behind the carousel when the choice is off',
    (tester) async {
      final video = File(p.join(temp.path, 'media', 'nds', 'videos', 'Harvest Moon DS.mp4'));
      // Synchronous: real I/O never completes in the test's fake time.
      video.parent.createSync(recursive: true);
      video.writeAsBytesSync(const [0, 0, 0, 24]);
      await tester.runAsync(() => CarouselVideoBackground.set(false));

      await open(tester, mode: 'carousel');
      LiquidMotionClock.instance.lowPower = false;
      await tester.tap(find.byKey(const ValueKey('Hidden Mysteries.nds')));
      await tester.pump(const Duration(milliseconds: 16));
      await settleIO(tester, rounds: 10);
      await tester.tap(find.byKey(const ValueKey('Harvest Moon DS.nds')));
      await tester.pump(const Duration(milliseconds: 400));
      await settleIO(tester, rounds: 40);
      expect(find.byType(VideoPlayer), findsNothing);
      expect(videos.created, 0);
      await close(tester);
    },
  );
}
