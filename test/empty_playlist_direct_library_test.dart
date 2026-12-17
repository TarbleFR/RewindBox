import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/config_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/providers/neo_assets_provider.dart';
import 'package:neostation/providers/retro_achievements_provider.dart';
import 'package:neostation/providers/scraping_provider.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/providers/sqlite_database_provider.dart';
import 'package:neostation/providers/system_background_provider.dart';
import 'package:neostation/providers/theme_provider.dart';
import 'package:neostation/screens/game_screen/my_games_list.dart';
import 'package:neostation/services/melonx_internal_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/themes/app_themes.dart';
import 'package:neostation/widgets/liquid_motion_clock.dart';
// Test filesystem boundary without an iOS container.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

class _Config extends SqliteConfigProvider {
  @override
  ConfigModel get config => ConfigModel.empty.copyWith(gameViewMode: 'grid');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late ThemeProvider theme;
  late Directory temp;
  late DatabaseTestHelper database;
  late PathProviderPlatform previousPaths;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [
        MapLocale('fr', AppLocale.fr),
        MapLocale('en', AppLocale.en),
      ],
      initLanguageCode: 'fr',
    );
    theme = await ThemeProvider.create();
  });

  tearDownAll(() => theme.dispose());

  setUp(() async {
    database = DatabaseTestHelper();
    final db = await database.setUp();
    for (final row in <Map<String, Object?>>[
      {'id': 'switch', 'folder_name': 'switch', 'real_name': 'Nintendo Switch'},
      {'id': 'gc', 'folder_name': 'gc', 'real_name': 'Nintendo GameCube'},
      {'id': 'ps2', 'folder_name': 'ps2', 'real_name': 'PlayStation 2'},
      {'id': 'snes', 'folder_name': 'snes', 'real_name': 'Super Nintendo'},
      {'id': '3ds', 'folder_name': '3ds', 'real_name': 'Nintendo 3DS'},
      {'id': 'favorites', 'folder_name': 'favorites', 'real_name': 'Favorites'},
    ]) {
      await db.insert('app_systems', row);
    }
    temp = await Directory.systemTemp.createTemp('rewindbox-empty-playlist-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(temp.path);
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
    messenger.setMockMethodCallHandler(
      MelonxInternalService.channel,
      (_) async => null,
    );
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(MelonxInternalService.channel, null);
    PathProviderPlatform.instance = previousPaths;
    LiquidMotionClock.instance.lowPower = false;
    SfxService().setEnabled(true);
    await database.tearDown();
    await temp.delete(recursive: true);
  });

  Future<void> settleIO(WidgetTester tester) async {
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  Future<void> openPlaylist(WidgetTester tester, SystemModel system) async {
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
              create: (_) => _Config(),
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
            home: SystemGamesList(
              system: system,
              fileProvider: FileProvider(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await settleIO(tester);
  }

  group('canonicalEmbeddedSystemKey', () {
    test('resolves cased and alias folders for all embedded engines', () {
      SystemModel make({
        String? id,
        required String folder,
        String icon = '',
        List<String> folders = const [],
      }) => SystemModel(
        id: id,
        folderName: folder,
        realName: folder,
        iconImage: icon,
        color: '#FFFFFF',
        folders: folders,
      );

      expect(
        SystemGamesList.canonicalEmbeddedSystemKey(
          make(id: 'switch', folder: 'Switch'),
        ),
        'switch',
      );
      expect(
        SystemGamesList.canonicalEmbeddedSystemKey(
          make(id: '53', folder: 'Nintendo Switch'),
        ),
        'switch',
      );
      expect(
        SystemGamesList.canonicalEmbeddedSystemKey(
          make(folder: 'Switch', icon: 'assets/images/systems/switch-icon.png'),
        ),
        'switch',
      );
      expect(
        SystemGamesList.canonicalEmbeddedSystemKey(
          make(folder: 'Nintendo Switch 2'),
        ),
        'switch2',
      );
      expect(
        SystemGamesList.canonicalEmbeddedSystemKey(make(folder: 'Xbox 360')),
        'xbox360',
      );
      expect(
        SystemGamesList.canonicalEmbeddedSystemKey(
          make(folder: 'Nintendo GameCube'),
        ),
        'gc',
      );
      expect(
        SystemGamesList.canonicalEmbeddedSystemKey(make(folder: 'ngc')),
        'gc',
      );
      expect(
        SystemGamesList.canonicalEmbeddedSystemKey(
          make(folder: 'Nintendo Wii'),
        ),
        'wii',
      );
      expect(
        SystemGamesList.canonicalEmbeddedSystemKey(
          make(folder: 'PlayStation 2'),
        ),
        'ps2',
      );
      expect(
        SystemGamesList.canonicalEmbeddedSystemKey(
          make(folder: 'Sony PlayStation 3'),
        ),
        'ps3',
      );
      expect(
        SystemGamesList.canonicalEmbeddedSystemKey(
          make(id: 'snes', folder: 'snes'),
        ),
        'snes',
      );
    });
  });

  testWidgets(
    'Switch with cased/alias folder opens directly in the empty playlist with its top-right import button',
    (tester) async {
      const aliasedSwitch = SystemModel(
        id: 'switch',
        folderName: 'Nintendo Switch',
        realName: 'Nintendo Switch',
        shortName: 'Switch',
        iconImage: 'assets/images/systems/switch-icon.png',
        color: '#E57373',
        folders: ['switch', 'Nintendo Switch'],
      );

      await openPlaylist(tester, aliasedSwitch);

      expect(
        find.byKey(const ValueKey('switch-playlist-empty')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('melonx-import-menu')), findsOneWidget);
      expect(find.byType(Switch), findsNothing);
      expect(
        find.text(AppLocale.fr[AppLocale.checkRomFiles]!),
        findsNothing,
      );
      expect(
        find.text(AppLocale.fr[AppLocale.recursiveScan]!),
        findsNothing,
      );
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  for (final system in const <SystemModel>[
    SystemModel(
      id: 'gc',
      folderName: 'gc',
      realName: 'Nintendo GameCube',
      shortName: 'GC',
      iconImage: '',
      color: '#673AB7',
    ),
    SystemModel(
      id: 'ps2',
      folderName: 'ps2',
      realName: 'PlayStation 2',
      shortName: 'PS2',
      iconImage: '',
      color: '#1976D2',
    ),
    SystemModel(
      id: 'snes',
      folderName: 'snes',
      realName: 'Super Nintendo',
      shortName: 'SNES',
      iconImage: '',
      color: '#7E57C2',
    ),
    SystemModel(
      id: '3ds',
      folderName: '3ds',
      realName: 'Nintendo 3DS',
      shortName: '3DS',
      iconImage: '',
      color: '#D32F2F',
    ),
    SystemModel(
      id: 'favorites',
      folderName: 'favorites',
      realName: 'Favorites',
      shortName: 'Favorites',
      iconImage: '',
      color: '#FF4081',
    ),
  ]) {
    testWidgets(
      'empty ${system.folderName} playlist skips the legacy NeoStation recursive-scan card',
      (tester) async {
        await openPlaylist(tester, system);

        expect(
          find.byKey(const ValueKey('switch-playlist-empty')),
          findsOneWidget,
        );
        expect(find.byType(Switch), findsNothing);
        expect(
          find.text(AppLocale.fr[AppLocale.checkRomFiles]!),
          findsNothing,
        );
        expect(
          find.text(AppLocale.fr[AppLocale.recursiveScan]!),
          findsNothing,
        );
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 2));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }
}
