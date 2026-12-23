import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/l10n/game_box_locale.dart';
import 'package:neostation/l10n/physical_media_locale.dart';
import 'package:neostation/models/config_model.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/screens/game_screen/game_details_card/tabs/game_details_box2d_tab.dart';
import 'package:neostation/screens/game_screen/my_games_grid.dart';
import 'package:neostation/screens/scraper_screen/scraper_contents/media_content.dart';
import 'package:neostation/services/game_box/game_box_batch.dart';
import 'package:neostation/services/game_box/game_box_media.dart';
import 'package:neostation/services/game_box/game_box_profile.dart';
import 'package:neostation/services/game_launch_manager.dart';
import 'package:neostation/services/physical_media/physical_media_database.dart';
import 'package:neostation/services/physical_media/physical_media_resolver.dart';
import 'package:neostation/services/screenscraper/media_downloader.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/themes/dark_theme.dart';
import 'package:neostation/widgets/game_box/game_box_geometry.dart';
import 'package:neostation/widgets/game_box/game_box_library.dart';
import 'package:neostation/widgets/game_box/game_box_scene.dart';
import 'package:neostation/widgets/game_box/game_box_surfaces.dart';
import 'package:neostation/widgets/game_launch_dialog.dart';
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

  group('RewindBox physical media catalog & ScreenScraper source', () {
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

    test('uses ScreenScraper exclusively for scraped physical media (no generic procedural source)', () {
      expect(
        PhysicalMediaSourceId.values,
        unorderedEquals(const [
          PhysicalMediaSourceId.userCustom,
          PhysicalMediaSourceId.screenScraper,
        ]),
      );
      expect(
        PhysicalMediaSourceRegistry.visualPriority(),
        const [
          PhysicalMediaSourceId.userCustom,
          PhysicalMediaSourceId.screenScraper,
        ],
      );
      final ssPolicy = PhysicalMediaSourceRegistry.policyOf(
        PhysicalMediaSourceId.screenScraper,
      );
      expect(ssPolicy.displayName, 'ScreenScraper');
      expect(ssPolicy.redistributionAllowedInRepo, isFalse);
      expect(ssPolicy.onDeviceFetchAllowed, isTrue);
      expect(ssPolicy.attributionLine, contains('support-2D'));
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
      expect(cdIdentity.hasVisualArt, isFalse);
      expect(cdIdentity.provenance.sourceId, isNull);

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
      final sw2 = PhysicalMediaResolver.resolve(
        game: _game(rom: 'mkw.nsp', name: 'Mario Kart World', systemId: 'switch2'),
        systemId: 'switch2',
      );
      expect(sw2.consoleProfile.inCartouche, isFalse);
      expect(sw2.mediumKind, PhysicalMediumKind.gameCard);
      expect(sw2.mediumShape.shapeId, 'switch2_card');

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

      final saturn = PhysicalMediaResolver.resolve(
        game: _game(rom: 'panzer.chd', name: 'Panzer Dragoon', systemId: 'sat'),
        systemId: 'sat',
      );
      expect(saturn.consoleProfile.inCartouche, isFalse);
      expect(saturn.mediumKind, PhysicalMediumKind.cd);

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

      final pico8 = PhysicalMediaResolver.resolve(
        game: _game(rom: 'celeste.p8.png', name: 'Celeste Classic', systemId: 'pico8'),
        systemId: 'pico8',
      );
      expect(pico8.isDigitalOnly, isTrue);
    });

    test('distinguishes unscraped state, ScreenScraper support-2D scan, and manual user custom image', () async {
      final game = _game(
        rom: 'mario64.z64',
        name: 'Super Mario 64',
        systemId: 'n64',
      );

      // 1) Not scraped yet -> no generic fallback source, sourceId is null
      final unscraped = PhysicalMediaResolver.resolve(
        game: game,
        systemId: 'n64',
        systemFolder: 'n64',
        fileProvider: fp,
        useCache: false,
      );
      expect(unscraped.hasVisualArt, isFalse);
      expect(unscraped.isScraped, isFalse);
      expect(unscraped.isCustomUserImage, isFalse);
      expect(unscraped.provenance.sourceId, isNull);
      expect(unscraped.provenance.policy, isNull);

      // 2) Plain ScreenScraper download into support2d/ (no boxmeta record)
      final store = GameBoxMediaStore(fp);
      final supportPath = store.canonicalPath(game, 'n64', 'support2d', 'png');
      File(supportPath)
        ..createSync(recursive: true)
        ..writeAsBytesSync(_tinyPng);

      final scraped = PhysicalMediaResolver.resolve(
        game: game,
        systemId: 'n64',
        systemFolder: 'n64',
        fileProvider: fp,
        useCache: false,
      );
      expect(scraped.hasVisualArt, isTrue);
      expect(scraped.isScraped, isTrue);
      expect(scraped.isCustomUserImage, isFalse);
      expect(scraped.supportImagePath, supportPath);
      expect(scraped.provenance.sourceId, PhysicalMediaSourceId.screenScraper);
      expect(scraped.provenance.policy?.displayName, 'ScreenScraper');

      // 3) User manual import -> preserved as userCustom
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
      expect(custom.isScraped, isFalse);
      expect(custom.supportImagePath, supportPath);
      expect(custom.provenance.sourceId, PhysicalMediaSourceId.userCustom);
    });
  });

  group('Scraper Media screen bottom support-2D option', () {
    testWidgets('places Original Media (support-2D) at the very bottom of Scraper > Media and toggles it', (tester) async {
      expect(MediaContentState.itemCount, 8);
      var enabled = <String>['fanart', 'ss', 'wheel', 'box2D', 'video'];
      final key = GlobalKey<MediaContentState>();

      await tester.pumpWidget(
        wrap(
          StatefulBuilder(
            builder: (context, setState) => MediaContent(
              key: key,
              isContentFocused: false,
              selectedContentIndex: 0,
              enabledTypes: enabled,
              onEnabledTypesChanged: (next) => setState(() => enabled = next),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Verify the option appears at the very bottom (after boxFaces).
      final mediaCtx = tester.element(find.byType(MediaContent));
      final supportLabel = find.text(
        PhysicalMediaLocale.text(mediaCtx, PhysicalMediaLocale.scrapeSupport),
      );
      expect(supportLabel, findsOneWidget);
      expect(
        find.textContaining('ScreenScraper'),
        findsOneWidget,
      );
      final boxFacesRect = tester.getRect(
        find.text(GameBoxLocale.text(mediaCtx, GameBoxLocale.scrapeBoxFaces)),
      );
      final supportRect = tester.getRect(supportLabel);
      expect(supportRect.top, greaterThan(boxFacesRect.top));

      // Toggle the last row (index 7 = 'support-2D') ON then OFF.
      key.currentState!.selectItem(MediaContentState.itemCount - 1);
      await tester.pump();
      expect(enabled, contains('support-2D'));
      expect(
        ScreenscraperMediaDownloader.expandMediaTypes(enabled),
        contains('support-2D'),
      );
      expect(GameBoxBatch.kindsOf(enabled), contains(GameBoxMediaKind.support));
      expect(GameBoxBatch.extraSourceKindsOf(enabled), isNot(contains(GameBoxMediaKind.support)));

      key.currentState!.selectItem(MediaContentState.itemCount - 1);
      await tester.pump();
      expect(enabled, isNot(contains('support-2D')));
    });
  });

  group('Widgets & 3D game box physical media integration', () {
    testWidgets('restored classic GameLaunchDialog omits launch animations and shows title', (tester) async {
      final game = _game(
        rom: 'mario64.z64',
        name: 'Super Mario 64',
        systemId: 'n64',
      );
      final sys = _system('n64', 'Nintendo 64');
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
      expect(find.byType(PhysicalMediaWidget), findsNothing);
      expect(find.text('Super Mario 64'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    testWidgets('PhysicalMediaWidget renders scraped support-2D directly and neutral placeholder when unscraped', (tester) async {
      final game = _game(rom: 'melee [GALE01].rvz', name: 'Super Smash Bros. Melee', systemId: 'gc');
      final unscraped = PhysicalMediaResolver.resolve(
        game: game,
        systemId: 'gc',
        systemFolder: 'gc',
        fileProvider: fp,
        useCache: false,
      );
      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 240,
            height: 240,
            child: PhysicalMediaWidget(identity: unscraped, title: game.name),
          ),
        ),
      );
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(PhysicalMediaWidget),
          matching: find.byType(Image),
        ),
        findsNothing,
        reason: 'no art on disk yet',
      );
      expect(
        find.descendant(
          of: find.byType(PhysicalMediaWidget),
          matching: find.byType(CustomPaint),
        ),
        findsNothing,
        reason: 'no procedural generic shape',
      );
      expect(find.text('Non scrapé'), findsOneWidget);

      // Write a scraped ScreenScraper support-2D PNG on disk.
      final store = GameBoxMediaStore(fp);
      final supportPath = store.canonicalPath(game, 'gc', 'support2d', 'png');
      File(supportPath)
        ..createSync(recursive: true)
        ..writeAsBytesSync(_tinyPng);

      final scraped = PhysicalMediaResolver.resolve(
        game: game,
        systemId: 'gc',
        systemFolder: 'gc',
        fileProvider: fp,
        useCache: false,
      );
      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 240,
            height: 240,
            child: PhysicalMediaWidget(identity: scraped, title: game.name),
          ),
        ),
      );
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(PhysicalMediaWidget),
          matching: find.byType(Image),
        ),
        findsOneWidget,
        reason: 'renders scraped support-2D directly',
      );
      expect(
        find.descendant(
          of: find.byType(PhysicalMediaWidget),
          matching: find.byType(CustomPaint),
        ),
        findsNothing,
        reason: 'no procedural generic shell around scan',
      );
      expect(find.text('Non scrapé'), findsNothing);
    });

    testWidgets('3D GameBoxScene displays authentic physical media across consoles & editions', (tester) async {
      final cases = [
        (
          'n64',
          _game(rom: 'mario64.z64', name: 'Super Mario 64', systemId: 'n64'),
          PhysicalMediumKind.cartridge,
          false,
        ),
        (
          'gc',
          _game(rom: 'melee [GALE01].rvz', name: 'Super Smash Bros. Melee', systemId: 'gc'),
          PhysicalMediumKind.miniDvd,
          true,
        ),
        (
          'dc',
          _game(rom: 'sa2.gdi', name: 'Sonic Adventure 2', systemId: 'dc'),
          PhysicalMediumKind.gdRom,
          true,
        ),
        (
          'psp',
          _game(rom: 'crisis [ULES-01044].cso', name: 'Crisis Core', systemId: 'psp'),
          PhysicalMediumKind.umd,
          false,
        ),
        (
          'ps2',
          _game(
            rom: 'Ridge Racer V (USA) [SLUS-20002].bin',
            name: 'Ridge Racer V',
            systemId: 'ps2',
            titleId: 'SLUS-20002',
          ),
          PhysicalMediumKind.cd,
          true,
        ),
        (
          '3ds',
          _game(rom: 'mk7.3ds', name: 'Mario Kart 7', systemId: '3ds'),
          PhysicalMediumKind.gameCard,
          false,
        ),
      ];

      for (final (sysId, game, expectedKind, expectedRound) in cases) {
        final identity = PhysicalMediaResolver.resolve(
          game: game,
          systemId: sysId,
          fileProvider: fp,
        );
        expect(identity.mediumKind, expectedKind, reason: sysId);

        final profile = GameBoxProfile.forSystem(sysId);
        final model = GameBoxModel(profile, physicalMedia: identity);
        final size = model.supportSize!;
        expect(size.$4, expectedRound, reason: '$sysId round flag');
        if (expectedKind == PhysicalMediumKind.miniDvd) {
          expect(size.$1, closeTo(80.0, 0.5), reason: 'GameCube 80 mm mini-DVD');
        } else if (expectedKind == PhysicalMediumKind.umd) {
          expect(size.$1, closeTo(65.0, 0.5), reason: 'PSP UMD shell');
        }

        final open = BoxOpening(
          lid: 1,
          support: profile.caseKind == GameBoxCaseKind.cardboard ? 1 : 0,
        );
        final target = BoxProjector(
          model: model,
          viewport: const Size(400, 400),
          pose: BoxPose.rest,
          opening: open,
        ).supportTakeTarget()!;
        final heldFront = open.copyWith(
          supportTake: 1,
          supportTakeTarget: target,
        );

        await tester.pumpWidget(
          wrap(
            SizedBox(
              width: 400,
              height: 400,
              child: GameBoxScene(
                model: model,
                art: GameBoxArt(title: game.name, physicalMedia: identity),
                opening: heldFront,
              ),
            ),
          ),
        );
        await tester.pump();
        final mediaWidget = tester.widget<PhysicalMediaWidget>(
          find.byType(PhysicalMediaWidget),
        );
        expect(mediaWidget.fillSurface, isTrue, reason: sysId);
        expect(mediaWidget.identity.mediumKind, expectedKind, reason: sysId);

        // Flip 180 degrees to verify authentic data-side / back-shell rendering.
        final heldBack = heldFront.copyWith(
          supportSpin: BoxM3.rotationY(3.141592653589793),
        );
        await tester.pumpWidget(
          wrap(
            SizedBox(
              width: 400,
              height: 400,
              child: GameBoxScene(
                model: model,
                art: GameBoxArt(title: game.name, physicalMedia: identity),
                opening: heldBack,
              ),
            ),
          ),
        );
        await tester.pump();
        if (expectedKind.isOpticalOrUmd) {
          final discBack = tester.widget<GameBoxDiscDataFace>(
            find.byType(GameBoxDiscDataFace),
          );
          expect(
            discBack.dataSurfaceColor,
            identity.mediumShape.dataSurfaceColor,
            reason: '$sysId authentic data side color',
          );
          expect(
            discBack.dualRingGdRom,
            expectedKind == PhysicalMediumKind.gdRom,
            reason: '$sysId GD-ROM dual ring',
          );
        } else {
          final cartBack = tester.widget<GameBoxCartridgeBack>(
            find.byType(GameBoxCartridgeBack),
          );
          expect(
            cartBack.bodyColorOverride,
            identity.mediumShape.bodyColor,
            reason: '$sysId authentic shell color',
          );
          expect(
            cartBack.rightLockTab,
            sysId == '3ds',
            reason: '$sysId 3DS lock tab',
          );
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      }
    });

    testWidgets('library Support style & provenance sheet reflect ScreenScraper vs unscraped state', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final games = [
        _game(rom: 'oot.z64', name: 'Ocarina of Time', systemId: 'n64'),
        _game(rom: 'no_art.z64', name: 'No Art Game', systemId: 'n64'),
      ];
      // Scrape support-2D for the first game only.
      final store = GameBoxMediaStore(fp);
      File(store.canonicalPath(games.first, 'n64', 'support2d', 'png'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(_tinyPng);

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

      // Details tab without box2d shows PhysicalMediaCard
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

      // Provenance sheet for scraped game shows ScreenScraper attribution
      final scrapedIdentity = PhysicalMediaResolver.resolve(
        game: games.first,
        systemId: 'n64',
        systemFolder: 'n64',
        fileProvider: fp,
        useCache: false,
      );
      await tester.pumpWidget(
        wrap(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => PhysicalMediaProvenanceSheet.show(
                context,
                identity: scrapedIdentity,
                title: games.first.name,
              ),
              child: const Text('open-scraped'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('open-scraped'));
      await tester.pumpAndSettle();
      expect(find.textContaining('ScreenScraper'), findsAtLeastNWidgets(1));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();

      // Provenance sheet for unscraped game guides the user to Scraper > Media
      final unscrapedIdentity = PhysicalMediaResolver.resolve(
        game: games.last,
        systemId: 'n64',
        systemFolder: 'n64',
        fileProvider: fp,
        useCache: false,
      );
      await tester.pumpWidget(
        wrap(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => PhysicalMediaProvenanceSheet.show(
                context,
                identity: unscrapedIdentity,
                title: games.last.name,
              ),
              child: const Text('open-unscraped'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('open-unscraped'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining(
          PhysicalMediaLocale.text(
            tester.element(find.byType(AlertDialog)),
            PhysicalMediaLocale.provenanceNotScraped,
          ),
        ),
        findsOneWidget,
      );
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
