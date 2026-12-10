import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/config_model.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/screens/game_screen/game_details_card/tabs/game_details_box2d_tab.dart';
import 'package:neostation/screens/game_screen/my_games_grid.dart';
import 'package:neostation/services/game_box/game_box_media.dart';
import 'package:neostation/services/game_launch_manager.dart';
import 'package:neostation/services/physical_media/physical_media_database.dart';
import 'package:neostation/services/physical_media/physical_media_resolver.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/themes/dark_theme.dart';
import 'package:neostation/widgets/game_box/game_box_library.dart';
import 'package:neostation/widgets/game_launch_dialog.dart';
import 'package:neostation/widgets/physical_media/console_launch_stage.dart';
import 'package:neostation/widgets/physical_media/physical_media_provenance_sheet.dart';
import 'package:neostation/widgets/physical_media/physical_media_widget.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestFileProvider extends FileProvider {
  _TestFileProvider(this.root);
  final String root;

  @override
  bool get isInitialized => true;

  @override
  String getMediaPath(
    String systemFolderName,
    String imageType,
    String romName,
    String extension,
  ) =>
      p.join(
        root,
        'media',
        systemFolderName,
        imageType,
        '${FileProvider.stripRomExtension(romName)}.$extension',
      );

  @override
  String getMediaDirectoryPath() => p.join(root, 'media');

  @override
  List<String> getEsdeMediaCandidates(
    String systemFolderName,
    String imageType,
    String romName,
  ) =>
      const [];
}

class _SupportStyleConfig extends SqliteConfigProvider {
  _SupportStyleConfig(this.style);
  final String style;

  @override
  ConfigModel get config => ConfigModel.empty.copyWith(
        gameCarouselCardStyle: style,
        gameViewMode: 'grid',
      );
}

final _tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

GameModel _game({
  required String rom,
  required String name,
  required String systemId,
  String? raHash,
  String? titleId,
}) =>
    GameModel(
      romname: rom,
      realname: name,
      name: name,
      year: '2001',
      developer: 'Studio',
      publisher: 'Publisher',
      genre: 'Action',
      players: '1-2',
      rating: 4.5,
      systemId: systemId,
      systemFolderName: systemId,
      romPath: '/roms/$systemId/$rom',
      raHash: raHash,
      titleId: titleId,
    );

SystemModel _system(String id, String name) => SystemModel(
      id: id,
      folderName: id,
      realName: name,
      iconImage: '',
      color: '#2563EB',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late _TestFileProvider fp;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [
        MapLocale('en', AppLocale.en),
        MapLocale('fr', AppLocale.fr),
      ],
      initLanguageCode: 'fr',
    );
    SfxService().setEnabled(false);
  });

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('rewindbox_physical_media_');
    fp = _TestFileProvider(tempDir.path);
    GameBoxLibrary.evictAll();
    PhysicalMediaResolver.evictAll();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('xyz.luan/gamepads'),
      (call) async => <Object>[],
    );
  });

  tearDown(() {
    GameBoxLibrary.evictAll();
    PhysicalMediaResolver.evictAll();
    GameLaunchManager().onDialogDisposed();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Widget wrap(Widget child, {bool disableAnimations = false}) => MediaQuery(
        data: MediaQueryData(
          size: const Size(1280, 720),
          disableAnimations: disableAnimations,
        ),
        child: ScreenUtilInit(
          designSize: const Size(640, 360),
          builder: (context, _) => MaterialApp(
            locale: const Locale('fr'),
            theme: darkTheme,
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: Scaffold(body: child),
          ),
        ),
      );

  group('RewindBox physical media catalog & edition identification', () {
    test('covers every single non-virtual system in assets/systems/*.json', () {
      final systemsDir = Directory('assets/systems');
      expect(systemsDir.existsSync(), isTrue);
      const virtualSystems = {'all', 'favorites', 'music'};
      final missing = <String>[];
      for (final entity in systemsDir.listSync()) {
        if (entity is! File || !entity.path.endsWith('.json')) continue;
        final id = p.basenameWithoutExtension(entity.path).toLowerCase();
        if (virtualSystems.contains(id)) continue;
        if (!PhysicalMediaCatalog.hasProfile(id)) {
          missing.add(id);
        }
      }
      expect(missing, isEmpty, reason: 'Uncovered systems: $missing');
      expect(PhysicalMediaCatalog.cartoucheConsoles.length, 19);
      expect(
        PhysicalMediaCatalog.rewindBoxOnlyProfiles.length,
        greaterThanOrEqualTo(25),
      );
    });

    test('replaces Cartouche non-reusable N64 mesh with original RewindBox model', () {
      final n64 = PhysicalMediaCatalog.profileFor('n64');
      expect(n64.inCartouche, isTrue);
      expect(n64.defaultMedium, PhysicalMediumKind.cartridge);
      expect(n64.loadMechanism, ConsoleLoadMechanism.topCartridgeSlot);
      expect(n64.mediumShape.shapeId, 'n64_rewindbox_original');
      expect(n64.mediumShape.replacesNonReusableReference, isTrue);
      final policy = PhysicalMediaSourceRegistry.policyOf(
        PhysicalMediaSourceId.proceduralGeneric,
      );
      expect(policy.licenseSummary, contains('GPL-3.0'));
      expect(policy.redistributionAllowedInRepo, isTrue);
    });

    test('distinguishes PS2 blue CD-ROM vs silver DVD-ROM without relying on extension', () {
      // Both games use the exact same `.chd` extension.
      final tekkenTag = _game(
        rom: 'Tekken Tag Tournament (Europe) [SLES-50001].chd',
        name: 'Tekken Tag Tournament',
        systemId: 'ps2',
      );
      final ffX = _game(
        rom: 'Final Fantasy X (Europe) [SLES-50490].chd',
        name: 'Final Fantasy X',
        systemId: 'ps2',
      );
      final cdIdentity = PhysicalMediaResolver.resolve(
        game: tekkenTag,
        systemId: 'ps2',
      );
      final dvdIdentity = PhysicalMediaResolver.resolve(
        game: ffX,
        systemId: 'ps2',
      );
      expect(cdIdentity.mediumKind, PhysicalMediumKind.cd);
      expect(cdIdentity.mediumShape.shapeId, 'ps2_blue_cd');
      expect(cdIdentity.provenance.matchedBy, PhysicalMediaMatchBasis.serial);
      expect(
        cdIdentity.onDeviceCandidateUrls[
            PhysicalMediaSourceId.playStationDataCenter],
        contains('SLES-50001-D.jpg'),
      );

      expect(dvdIdentity.mediumKind, PhysicalMediumKind.dvd);
      expect(dvdIdentity.mediumShape.shapeId, 'ps2_silver_dvd');
      expect(dvdIdentity.provenance.matchedBy, PhysicalMediaMatchBasis.serial);
    });

    test('prioritizes hash over serial over title/region over platform default', () {
      final zeldaHash = _game(
        rom: 'oot.z64',
        name: 'Ocarina of Time',
        systemId: 'n64',
        raHash: '5bd1fe107bf8106b2ab6650abecd54d6',
      );
      final byHash = PhysicalMediaDatabase.identify(
        game: zeldaHash,
        systemId: 'n64',
      );
      expect(byHash.matchBasis, PhysicalMediaMatchBasis.hash);
      expect(byHash.mediumKind, PhysicalMediumKind.cartridge);
      expect(byHash.editionLabel, contains('Or'));

      final ps3Digital = _game(
        rom: 'Journey.pkg',
        name: 'Journey',
        systemId: 'ps3',
        titleId: 'NPEA00288',
      );
      final bySerial = PhysicalMediaDatabase.identify(
        game: ps3Digital,
        systemId: 'ps3',
      );
      expect(bySerial.matchBasis, PhysicalMediaMatchBasis.serial);
      expect(bySerial.mediumKind, PhysicalMediumKind.digital);
      expect(bySerial.isDigitalOnly, isTrue);

      final ps3Bluray = _game(
        rom: 'Demon Souls.iso',
        name: "Demon's Souls",
        systemId: 'ps3',
        titleId: 'BLES00932',
      );
      final byBluraySerial = PhysicalMediaDatabase.identify(
        game: ps3Bluray,
        systemId: 'ps3',
      );
      expect(byBluraySerial.mediumKind, PhysicalMediumKind.bluRay);
      expect(byBluraySerial.isDigitalOnly, isFalse);
    });

    test('covers Switch 2, 3DS, Wii U, PS3, Saturn, PC Engine, GameCube, Dreamcast, PSP & digital editions', () {
      // Consoles absent from Cartouche
      final sw2 = PhysicalMediaResolver.resolve(
        game: _game(rom: 'mkw.nsp', name: 'Mario Kart World', systemId: 'switch2'),
        systemId: 'switch2',
      );
      expect(sw2.consoleProfile.inCartouche, isFalse);
      expect(sw2.mediumKind, PhysicalMediumKind.gameCard);
      expect(sw2.mediumShape.shapeId, 'switch2_card');
      expect(sw2.consoleProfile.loadMechanism, ConsoleLoadMechanism.topCardSlot);

      final n3dsCard = PhysicalMediaResolver.resolve(
        game: _game(
          rom: 'A Link Between Worlds [CTR-P-BZLP].cia',
          name: 'A Link Between Worlds',
          systemId: '3ds',
        ),
        systemId: '3ds',
      );
      expect(n3dsCard.consoleProfile.inCartouche, isFalse);
      expect(n3dsCard.mediumKind, PhysicalMediumKind.gameCard);
      expect(n3dsCard.mediumShape.rightLockTab, isTrue);

      final n3dsEshop = PhysicalMediaResolver.resolve(
        game: _game(
          rom: 'BoxBoy [CTR-N-JCVP].cia',
          name: 'BoxBoy!',
          systemId: '3ds',
        ),
        systemId: '3ds',
      );
      expect(n3dsEshop.isDigitalOnly, isTrue);
      expect(n3dsEshop.mediumKind, PhysicalMediumKind.digital);

      final pce = PhysicalMediaResolver.resolve(
        game: _game(rom: 'bonk.pce', name: "Bonk's Adventure", systemId: 'pce'),
        systemId: 'pce',
      );
      expect(pce.consoleProfile.inCartouche, isFalse);
      expect(pce.mediumKind, PhysicalMediumKind.huCard);
      expect(pce.consoleProfile.loadMechanism, ConsoleLoadMechanism.frontHuCardSlide);

      final saturn = PhysicalMediaResolver.resolve(
        game: _game(rom: 'panzer.chd', name: 'Panzer Dragoon', systemId: 'sat'),
        systemId: 'sat',
      );
      expect(saturn.consoleProfile.inCartouche, isFalse);
      expect(saturn.mediumKind, PhysicalMediumKind.cd);
      expect(saturn.consoleProfile.loadMechanism, ConsoleLoadMechanism.topDiscLid);

      // GameCube mini-DVD, Dreamcast GD-ROM, PSP UMD
      final gc = PhysicalMediaResolver.resolve(
        game: _game(rom: 'Melee [GALE01].rvz', name: 'Super Smash Bros. Melee', systemId: 'gc'),
        systemId: 'gc',
      );
      expect(gc.mediumKind, PhysicalMediumKind.miniDvd);
      expect(gc.mediumShape.discDiameterRatio, lessThan(0.8));

      final dc = PhysicalMediaResolver.resolve(
        game: _game(rom: 'Jet Set Radio [MK-51058].chd', name: 'Jet Set Radio', systemId: 'dc'),
        systemId: 'dc',
      );
      expect(dc.mediumKind, PhysicalMediumKind.gdRom);
      expect(dc.mediumShape.dualRingGdRom, isTrue);

      final psp = PhysicalMediaResolver.resolve(
        game: _game(rom: 'Crisis Core [ULES-01044].cso', name: 'Crisis Core', systemId: 'psp'),
        systemId: 'psp',
      );
      expect(psp.mediumKind, PhysicalMediumKind.umd);
      expect(psp.consoleProfile.loadMechanism, ConsoleLoadMechanism.umdRearDoor);

      // Digital-only platform
      final pico8 = PhysicalMediaResolver.resolve(
        game: _game(rom: 'celeste.p8.png', name: 'Celeste Classic', systemId: 'pico8'),
        systemId: 'pico8',
      );
      expect(pico8.isDigitalOnly, isTrue);
      expect(pico8.consoleProfile.loadMechanism, ConsoleLoadMechanism.digitalActivation);
    });

    test('preserves user custom image and falls back to console-faithful generic when missing', () async {
      final game = _game(
        rom: 'mario64.z64',
        name: 'Super Mario 64',
        systemId: 'n64',
      );
      // 1) No visual on disk -> generic console-faithful procedural fallback
      final fallback = PhysicalMediaResolver.resolve(
        game: game,
        systemId: 'n64',
        systemFolder: 'n64',
        fileProvider: fp,
        useCache: false,
      );
      expect(fallback.hasVisualArt, isFalse);
      expect(fallback.isGenericFallback, isTrue);
      expect(fallback.provenance.sourceId, PhysicalMediaSourceId.proceduralGeneric);

      // 2) User imports a custom support image -> preserved & prioritized
      final store = GameBoxMediaStore(fp);
      final supportPath = store.canonicalPath(game, 'n64', 'support2d', 'png');
      File(supportPath)
        ..createSync(recursive: true)
        ..writeAsBytesSync(_tinyPng);
      await store.recordManualFace(game, 'n64', GameBoxMediaKind.support, supportPath);

      final custom = PhysicalMediaResolver.resolve(
        game: game,
        systemId: 'n64',
        systemFolder: 'n64',
        fileProvider: fp,
        useCache: false,
      );
      expect(custom.hasVisualArt, isTrue);
      expect(custom.isCustomUserImage, isTrue);
      expect(custom.isGenericFallback, isFalse);
      expect(custom.supportImagePath, supportPath);
      expect(custom.provenance.sourceId, PhysicalMediaSourceId.userCustom);
    });

    test('verifies source reuse policies do not allow repo redistribution of third-party art', () {
      for (final source in [
        PhysicalMediaSourceId.screenScraper,
        PhysicalMediaSourceId.launchBoxGamesDb,
        PhysicalMediaSourceId.playStationDataCenter,
        PhysicalMediaSourceId.gameTdb,
      ]) {
        final policy = PhysicalMediaSourceRegistry.policyOf(source);
        expect(policy.redistributionAllowedInRepo, isFalse, reason: source.name);
        expect(policy.onDeviceFetchAllowed, isTrue, reason: source.name);
        expect(policy.attributionLine, isNotEmpty);
      }
      expect(
        PhysicalMediaSourceRegistry.policyOf(PhysicalMediaSourceId.noIntroRedump)
            .licenseSummary,
        contains('CC BY-SA 4.0'),
      );
    });

    test('enforces Cartouche clearance invariant: lids/flaps/trays open before insertion', () {
      for (final profile in PhysicalMediaCatalog.allProfiles) {
        final steps = profile.launchSteps;
        expect(steps, isNotEmpty, reason: profile.id);
        final clearanceIdx = steps.indexWhere((s) => s.requiresClearance);
        if (clearanceIdx >= 0) {
          expect(
            clearanceIdx,
            greaterThan(0),
            reason: '${profile.id} must open/prepare before inserting medium',
          );
          final prep = steps[clearanceIdx - 1];
          expect(
            prep.partStates.values.any((v) => v >= 0.9),
            isTrue,
            reason: '${profile.id} opening part must be open before clearance step',
          );
        }
      }
    });
  });

  group('Widgets & real launch path verification', () {
    testWidgets('renders cartridge (N64), disc (GameCube), UMD (PSP), and missing console (Switch 2) animations', (tester) async {
      final cases = [
        (
          _game(rom: 'mario64.z64', name: 'Super Mario 64', systemId: 'n64'),
          _system('n64', 'Nintendo 64'),
          'n64_topCartridgeSlot',
        ),
        (
          _game(rom: 'melee [GALE01].rvz', name: 'Super Smash Bros. Melee', systemId: 'gc'),
          _system('gc', 'Nintendo GameCube'),
          'gc_topDiscLid',
        ),
        (
          _game(rom: 'crisis [ULES-01044].cso', name: 'Crisis Core', systemId: 'psp'),
          _system('psp', 'PlayStation Portable'),
          'psp_umdRearDoor',
        ),
        (
          _game(rom: 'mkw.nsp', name: 'Mario Kart World', systemId: 'switch2'),
          _system('switch2', 'Nintendo Switch 2'),
          'switch2_topCardSlot',
        ),
      ];

      for (final (game, sys, keySuffix) in cases) {
        await tester.pumpWidget(
          wrap(
            GameLaunchDialog(
              game: game,
              system: sys,
              fileProvider: fp,
              onGameClosed: () {},
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(
          find.byKey(ValueKey('console_launch_stage_$keySuffix')),
          findsOneWidget,
          reason: keySuffix,
        );
        expect(find.byType(PhysicalMediaWidget), findsOneWidget);
        expect(find.text(game.name), findsAtLeastNWidgets(1));
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      }
    });

    testWidgets('uses short transition when Reduce Motion is enabled', (tester) async {
      final gc = PhysicalMediaResolver.resolve(
        game: _game(rom: 'windwaker [GZLP01].rvz', name: 'Wind Waker', systemId: 'gc'),
        systemId: 'gc',
      );
      expect(
        gc.consoleProfile.totalDurationMs(reducedMotion: true, isDigitalOnly: false),
        lessThan(400),
      );
      expect(
        gc.consoleProfile.totalDurationMs(reducedMotion: false, isDigitalOnly: false),
        greaterThan(700),
      );

      await tester.pumpWidget(
        wrap(
          ConsoleLaunchStage(
            identity: gc,
            gameTitle: 'The Legend of Zelda: The Wind Waker',
            statusText: '',
            forceReducedMotion: true,
          ),
          disableAnimations: true,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(find.byType(PhysicalMediaWidget), findsOneWidget);
    });

    testWidgets('shows launch error clearly and returns to library cleanly', (tester) async {
      var closedCount = 0;
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(1280, 720)),
          child: ScreenUtilInit(
            designSize: const Size(640, 360),
            builder: (context, _) => MaterialApp(
              navigatorKey: navKey,
              locale: const Locale('fr'),
              theme: darkTheme,
              localizationsDelegates:
                  FlutterLocalization.instance.localizationsDelegates,
              supportedLocales: FlutterLocalization.instance.supportedLocales,
              home: Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      navKey.currentState!.push(
                        DialogRoute<void>(
                          context: navKey.currentContext!,
                          barrierDismissible: false,
                          builder: (_) => GameLaunchDialog(
                            game: _game(
                              rom: 'broken.iso',
                              name: 'Broken Title',
                              systemId: 'ps3',
                              titleId: 'BLES00932',
                            ),
                            system: _system('ps3', 'PlayStation 3'),
                            fileProvider: fp,
                            onGameClosed: () => closedCount++,
                            initialErrorMessage: 'Firmware PS3 manquant',
                            initialErrorDetails: 'PS3UPDAT.PUP introuvable',
                          ),
                        ),
                      );
                    },
                    child: const Text('launch-broken'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('launch-broken'));
      await tester.pumpAndSettle();

      expect(find.text('Firmware PS3 manquant'), findsOneWidget);
      expect(find.text('PS3UPDAT.PUP introuvable'), findsOneWidget);
      final backBtn = find.byKey(const ValueKey('console_launch_back_to_library'));
      expect(backBtn, findsOneWidget);

      await tester.tap(backBtn);
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(closedCount, 1);
      expect(find.text('launch-broken'), findsOneWidget);
    });

    testWidgets('library Support style displays physical media & provenance sheet without breaking config', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final games = [
        _game(rom: 'oot.z64', name: 'Ocarina of Time', systemId: 'n64'),
        _game(rom: 'no_art.z64', name: 'No Art Game', systemId: 'n64'),
      ];
      await tester.pumpWidget(
        ChangeNotifierProvider<SqliteConfigProvider>(
          create: (_) => _SupportStyleConfig('support'),
          child: wrap(
            GamesGrid(
              system: _system('n64', 'Nintendo 64'),
              games: games,
              selectedIndex: 0,
              fileProvider: fp,
              onGameSelected: (_) {},
              onBack: () {},
              onPlay: () {},
              onFavorite: () {},
              onRandom: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(PhysicalMediaCard), findsNWidgets(2));
      expect(find.byType(PhysicalMediaWidget), findsNWidgets(2));

      // Details tab without box2d shows console-faithful physical support
      await tester.pumpWidget(
        wrap(
          Stack(
            children: [
              GameDetailsBox2dTab(
                system: _system('switch2', 'Nintendo Switch 2'),
                game: _game(rom: 'mkw.nsp', name: 'Mario Kart World', systemId: 'switch2'),
                fileProvider: fp,
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(PhysicalMediaCard), findsOneWidget);

      // Provenance sheet displays source & license terms
      final identity = PhysicalMediaResolver.resolve(
        game: games.last,
        systemId: 'n64',
        fileProvider: fp,
      );
      await tester.pumpWidget(
        wrap(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => PhysicalMediaProvenanceSheet.show(
                context,
                identity: identity,
                title: games.last.name,
              ),
              child: const Text('open-provenance'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open-provenance'));
      await tester.pumpAndSettle();
      expect(find.textContaining('GPL-3.0-or-later'), findsAtLeastNWidgets(1));
      await tester.pumpWidget(const SizedBox());
    });

    test('preserves settings persistence (ConfigModel) and session lifecycle (GameLaunchManager)', () async {
      final original = ConfigModel.empty.copyWith(
        romFolders: ['/roms'],
        detectedSystems: ['n64', 'gc', 'psp', 'switch2'],
        gameViewMode: 'carousel',
        gameCarouselCardStyle: 'support',
      );
      final encoded = original.toJson();
      final decoded = ConfigModel.fromJson(encoded);
      expect(decoded.gameCarouselCardStyle, 'support');
      expect(decoded.romFolders, ['/roms']);
      expect(decoded.detectedSystems, ['n64', 'gc', 'psp', 'switch2']);
      expect(decoded.gameViewMode, 'carousel');

      final mgr = GameLaunchManager();
      await mgr.beginSession();
      expect(mgr.phase, GameLaunchPhase.launching);
      mgr.onGameStarted(emulatorExe: 'embedded');
      expect(mgr.phase, GameLaunchPhase.playing);
      mgr.userDismiss();
      expect(mgr.phase, GameLaunchPhase.closing);
      mgr.completeClose();
      expect(mgr.phase, GameLaunchPhase.closed);
      mgr.onDialogDisposed();
      await Future<void>.delayed(Duration.zero);
      expect(mgr.phase, isNull);
    });
  });
}
