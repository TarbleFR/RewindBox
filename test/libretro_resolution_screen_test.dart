// "Resolution and picture" of a console (Build 455, docs/libretro-resolution.md
// § 5): System Settings › Emulators and the Consoles tab show, for each core
// of the console, the internal resolutions it really offers (native first),
// save the choice for every game of the core where the in-game menu saves it,
// refuse it while a game runs, and explain a core without internal
// resolution. Real files in a temporary folder; the session probe is
// simulated.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart' show CupertinoLocalizations, DefaultCupertinoLocalizations;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/libretro_locale.dart';
import 'package:neostation/screens/libretro/libretro_resolution_screen.dart';
import 'package:neostation/screens/libretro/libretro_video_metal_settings_screen.dart';
import 'package:neostation/services/libretro_core_option_store.dart';
import 'package:neostation/services/libretro_resolution_service.dart';
import 'package:neostation/services/libretro_video_settings_service.dart';
import 'package:path/path.dart' as p;

const _gamepads = MethodChannel('xyz.luan/gamepads');

/// English Material and Cupertino texts for any locale, so the page can be
/// pumped in every NeoStation language.
class _AnyLocaleDelegate<T> extends LocalizationsDelegate<T> {
  const _AnyLocaleDelegate(this.loader);

  final Future<T> Function(Locale locale) loader;

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<T> load(Locale locale) => loader(locale);

  @override
  bool shouldReload(covariant LocalizationsDelegate<T> old) => false;
}

const _materialTexts = _AnyLocaleDelegate<MaterialLocalizations>(DefaultMaterialLocalizations.load);
const _cupertinoTexts = _AnyLocaleDelegate<CupertinoLocalizations>(DefaultCupertinoLocalizations.load);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  late Directory config;
  var active = false;

  String t(String locale, String key, [Map<String, Object?> values = const <String, Object?>{}]) =>
      LibretroLocale.format(Locale(locale), key, values);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('neostation-resolution-screen-');
    config = Directory(p.join(root.path, 'Config'));
    await config.create(recursive: true);
    active = false;
    messenger.setMockMethodCallHandler(_gamepads, (call) async => <dynamic>[]);
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(_gamepads, null);
    if (await root.exists()) await root.delete(recursive: true);
  });

  LibretroResolutionService service() => LibretroResolutionService(
        configDirectory: () async => config,
        store: LibretroCoreOptionStore(configDirectory: () async => config, sessionProbe: () async => active),
      );

  /// The page reads and writes real files: real time, then a pump, until
  /// [done] holds.
  Future<void> settle(WidgetTester tester, bool Function() done) async {
    for (var round = 0; round < 400; round++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (done()) {
        await tester.pump();
        return;
      }
    }
    fail('the page did not settle');
  }

  Future<void> pumpPage(
    WidgetTester tester,
    String console, {
    Locale locale = const Locale('en'),
    LibretroVideoSettingsService? videoService,
  }) async {
    tester.view.physicalSize = const Size(1200, 3000);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      locale: locale,
      supportedLocales: <Locale>[locale],
      localizationsDelegates: const <LocalizationsDelegate<Object?>>[_materialTexts, _cupertinoTexts],
      home: LibretroResolutionScreen(
        key: ValueKey('resolution-screen-$console'),
        console: console,
        service: service(),
        videoService: videoService,
      ),
    ));
    await settle(tester, () => find.byType(CircularProgressIndicator).evaluate().isEmpty);
  }

  Finder chip(String core, String value) => find.byKey(ValueKey('libretro-resolution-$core-$value'));

  bool selected(WidgetTester tester, String core, String value) =>
      tester.widget<ChoiceChip>(chip(core, value)).selected;

  testWidgets('each core of the console with its real values, native selected by default', (tester) async {
    await pumpPage(tester, 'psx');
    expect(find.text('Resolution and picture · PlayStation'), findsOneWidget);
    expect(find.text(t('en', 'resolutionConsoleIntro', {'console': 'PlayStation'})), findsOneWidget);
    expect(find.text('Beetle PSX HW (default)'), findsOneWidget);
    expect(find.text('Beetle PSX'), findsOneWidget);
    for (final core in <String>['mednafen_psx_hw', 'mednafen_psx']) {
      for (final value in <String>['1x(native)', '2x', '4x', '8x']) {
        expect(chip(core, value), findsOneWidget, reason: '$core $value');
      }
      expect(selected(tester, core, '1x(native)'), isTrue, reason: core);
    }
    // 16x: Beetle PSX HW with Vulkan, its default renderer; the software core
    // keeps the 8x limit (16x needs about 600 MiB in software).
    expect(chip('mednafen_psx_hw', '16x'), findsOneWidget);
    expect(chip('mednafen_psx', '16x'), findsNothing);
    expect(find.text('Native'), findsNWidgets(2));
    expect(find.text('×2'), findsNWidgets(2));
    expect(find.text(t('en', 'resolutionInGameHint')), findsOneWidget);
  });

  testWidgets('a choice is saved for every game of the core and shown selected', (tester) async {
    await pumpPage(tester, 'psp');
    expect(find.text('Native · 480 × 272'), findsOneWidget);
    await tester.tap(chip('ppsspp', '960x544'));
    await settle(tester, () => selected(tester, 'ppsspp', '960x544'));
    final stored = LibretroCoreOptionStore.decode(File(p.join(config.path, 'PPSSPP.json')).readAsStringSync());
    expect(stored, <String, String>{'ppsspp_internal_resolution': '960x544'});
    expect(selected(tester, 'ppsspp', '480x272'), isFalse);
    expect(find.textContaining(t('en', 'resolutionFromCore', {'core': 'PPSSPP'})), findsOneWidget);
  });

  testWidgets('while a game runs nothing is written and the page says why', (tester) async {
    await pumpPage(tester, 'psp');
    active = true;
    await tester.tap(chip('ppsspp', '1440x816'));
    await settle(tester, () => find.text(t('en', 'resolutionSessionActive')).evaluate().isNotEmpty);
    expect(File(p.join(config.path, 'PPSSPP.json')).existsSync(), isFalse);
    expect(selected(tester, 'ppsspp', '480x272'), isTrue);
  });

  testWidgets('a 2D core is explained instead of offering values', (tester) async {
    await pumpPage(tester, 'snes');
    expect(find.byKey(const ValueKey('libretro-resolution-unsupported-snes9x')), findsOneWidget);
    expect(find.text(t('en', 'resolutionUnsupported', {'core': 'Snes9x'})), findsOneWidget);
    expect(find.text(t('en', 'resolutionUnsupportedFooter', {'core': 'Snes9x'})), findsOneWidget);
    expect(find.text(t('en', 'resolutionInapplicableFooter', {'core': 'Snes9x'})), findsNothing);
    expect(find.byType(ChoiceChip), findsNothing);
  });

  testWidgets('an option that did not apply at the last launch is explained, not offered', (tester) async {
    // PPSSPP in its software context (no OpenGL ES context): the session
    // recorded the option it found without offering it.
    final snapshot = File(p.join(config.path, 'Resolution', 'ppsspp.json'));
    snapshot.parent.createSync(recursive: true);
    snapshot.writeAsStringSync(jsonEncode(<String, Object?>{
      'version': 1,
      'coreId': 'ppsspp',
      'libraryName': 'PPSSPP',
      'renderer': 'software',
      'internalResolution': null,
      'inapplicableKey': 'ppsspp_internal_resolution',
    }));
    await pumpPage(tester, 'psp');
    expect(find.byKey(const ValueKey('libretro-resolution-unsupported-ppsspp')), findsOneWidget);
    expect(find.text(t('en', 'resolutionInapplicableFooter', {'core': 'PPSSPP'})), findsOneWidget);
    expect(find.text(t('en', 'resolutionUnsupportedFooter', {'core': 'PPSSPP'})), findsNothing);
    expect(find.byType(ChoiceChip), findsNothing);
  });

  testWidgets('games with their own resolution are counted, and kept', (tester) async {
    // Synchronous I/O: real asynchronous I/O never completes in the test's
    // fake time outside runAsync.
    final games = File(p.join(config.path, 'Games', 'Mupen64Plus-Next.json'));
    games.parent.createSync(recursive: true);
    games.writeAsStringSync(jsonEncode(<String, Object?>{
      'version': 1,
      'games': <String, Object?>{
        'n64/A.z64': <String, String>{'mupen64plus-43screensize': '1280x960'},
      },
    }));
    await pumpPage(tester, 'n64');
    expect(find.text(t('en', 'resolutionGamesOwn', {'count': 1})), findsOneWidget);
    // Native by default although the core's own default is 640x480.
    expect(selected(tester, 'mupen64plus_next', '320x240'), isTrue);
    expect(find.text('×4.5 · 1440 × 1080'), findsOneWidget);
    await tester.tap(chip('mupen64plus_next', '640x480'));
    await settle(tester, () => selected(tester, 'mupen64plus_next', '640x480'));
    expect(jsonDecode(games.readAsStringSync())['games']['n64/A.z64']['mupen64plus-43screensize'], '1280x960');
  });

  testWidgets('French: factors with a decimal comma, translated texts', (tester) async {
    await pumpPage(tester, 'n64', locale: const Locale('fr'));
    expect(find.text('Résolution et image · Nintendo 64'), findsOneWidget);
    expect(find.text('×4,5 · 1440 × 1080'), findsOneWidget);
    expect(find.text(t('fr', 'resolutionInGameHint')), findsOneWidget);
  });

  testWidgets('GBA (mGBA) unlocks Metal 4 / MetalFX target resolution selector and shows output size',
      (tester) async {
    final stored = <String, Object?>{};
    final videoSvc = LibretroVideoSettingsService(
      frontendDirectory: () async => root,
      readSnapshot: ({required String directory, required String console}) async => <String, dynamic>{
        'console': Map<String, Object?>.from(stored),
        'games': <String, Object?>{},
      },
      writeSetting: ({
        required String directory,
        required String console,
        String? game,
        required String key,
        Object? value,
      }) async {
        stored[key] = value;
        return true;
      },
      readDiagnostics: () async => <String, dynamic>{'metalFXSupported': true},
      isSessionActive: () async => active,
    );

    await pumpPage(tester, 'gba', locale: const Locale('fr'), videoService: videoSvc);
    expect(find.byKey(const ValueKey('libretro-resolution-unsupported-mgba')), findsNothing);
    expect(selected(tester, 'mgba', '1'), isTrue);
    expect(find.textContaining('240 × 160'), findsWidgets);

    await tester.tap(chip('mgba', '4'));
    await settle(tester, () => selected(tester, 'mgba', '4'));
    expect(stored[LibretroVideoSettings.keyGbaRenderScale], '4');
    expect(stored[LibretroVideoSettings.keyUpscaleMode], 'metalfx');
    expect(find.textContaining('240 × 160 → 960 × 640'), findsOneWidget);

    await tester.tap(chip('mgba', 'screen'));
    await settle(tester, () => selected(tester, 'mgba', 'screen'));
    expect(stored[LibretroVideoSettings.keyGbaRenderScale], 'screen');
    expect(stored[LibretroVideoSettings.keyUpscaleMode], 'metalfx');
    expect(find.textContaining('240 × 160 → ${t('fr', 'resolutionScreenNative')}'), findsOneWidget);

    active = true;
    await tester.tap(chip('mgba', '2'));
    await settle(tester, () => find.text(t('fr', 'resolutionSessionActive')).evaluate().isNotEmpty);
    expect(stored[LibretroVideoSettings.keyGbaRenderScale], 'screen');
  });

  testWidgets('resolution screen card subtitle hides GBA mention on non-GBA consoles', (tester) async {
    await pumpPage(tester, 'gba', locale: const Locale('fr'));
    expect(find.text(t('fr', 'videoMetalCardSubtitle')), findsOneWidget);
    expect(find.text(t('fr', 'videoMetalCardSubtitleGeneral')), findsNothing);

    for (final console in <String>['snes', 'n64']) {
      await pumpPage(tester, console, locale: const Locale('fr'));
      expect(find.text(t('fr', 'videoMetalCardSubtitleGeneral')), findsOneWidget, reason: console);
      expect(find.text(t('fr', 'videoMetalCardSubtitle')), findsNothing, reason: console);
      expect(t('fr', 'videoMetalCardSubtitleGeneral'), isNot(contains('GBA')));
    }
  });

  testWidgets('Metal 4 settings screen keeps GBA color/2D options on GBA only and simplifies other consoles',
      (tester) async {
    Future<void> pumpVideoScreen(
      String console,
      LibretroVideoSettingsService videoSvc, {
      Locale locale = const Locale('fr'),
    }) async {
      tester.view.physicalSize = const Size(1200, 3000);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        locale: locale,
        supportedLocales: <Locale>[locale],
        localizationsDelegates: const <LocalizationsDelegate<Object?>>[_materialTexts, _cupertinoTexts],
        home: LibretroVideoMetalSettingsScreen(
          key: ValueKey('video-screen-$console'),
          console: console,
          service: videoSvc,
        ),
      ));
      await settle(tester, () => find.byType(CircularProgressIndicator).evaluate().isEmpty);
    }

    LibretroVideoSettingsService makeVideoService(
      Map<String, Object?> stored, {
      Map<String, Object?> games = const <String, Object?>{},
    }) =>
        LibretroVideoSettingsService(
          frontendDirectory: () async => root,
          readSnapshot: ({required String directory, required String console}) async => <String, dynamic>{
            'console': Map<String, Object?>.from(stored),
            'games': games,
          },
          writeSetting: ({
            required String directory,
            required String console,
            String? game,
            required String key,
            Object? value,
          }) async {
            stored[key] = value;
            return true;
          },
          readDiagnostics: () async => <String, dynamic>{
            'metal4Supported': true,
            'metalFXSupported': true,
            'metalFXFrameInterpSupported': true,
            'hdrSupported': true,
            'maxRefreshRate': 120,
          },
          isSessionActive: () async => active,
        );

    final gbaStored = <String, Object?>{};
    await pumpVideoScreen('gba', makeVideoService(gbaStored));
    expect(find.text(t('fr', 'videoColorSection')), findsOneWidget);
    expect(find.text(t('fr', 'videoColorProfileGbaLcd'), skipOffstage: false), findsOneWidget);
    expect(find.byKey(const ValueKey('libretro-video-gamma-slider')), findsOneWidget);
    expect(find.text(t('fr', 'videoUpscaleHd2d'), skipOffstage: false), findsOneWidget);
    expect(find.byKey(const ValueKey('libretro-video-hdr-switch')), findsOneWidget);
    expect(find.byKey(const ValueKey('fi_off')), findsOneWidget);

    final snesStored = <String, Object?>{
      LibretroVideoSettings.keyHdrEnabled: true,
      LibretroVideoSettings.keyColorProfile: 'gba_lcd',
      LibretroVideoSettings.keyGamma: 1.3,
      LibretroVideoSettings.keyContrast: 1.2,
      LibretroVideoSettings.keySaturation: 1.2,
      LibretroVideoSettings.keyUpscaleMode: 'hd_2d',
      LibretroVideoSettings.keyFrameInterp: 'auto',
    };
    final snesSvc = makeVideoService(
      snesStored,
      games: <String, Object?>{
        'snes/gba_only.sfc': <String, Object?>{LibretroVideoSettings.keyColorProfile: 'gba_lcd'},
      },
    );
    final snesSnap = await snesSvc.loadForConsole('snes');
    expect(snesSnap.settings.colorProfile, 'off');
    expect(snesSnap.settings.gamma, 1.0);
    expect(snesSnap.settings.contrast, 1.0);
    expect(snesSnap.settings.saturation, 1.0);
    expect(snesSnap.settings.upscaleMode, 'standard');
    expect(snesSnap.settings.hdrEnabled, isTrue);
    expect(snesSnap.settings.frameInterp, 'auto');
    expect(snesSnap.gamesWithOverrides, 0);

    final snesMfxSvc = makeVideoService(<String, Object?>{
      LibretroVideoSettings.keyHdrEnabled: true,
      LibretroVideoSettings.keyUpscaleMode: 'metalfx',
      LibretroVideoSettings.keyFrameInterp: 'auto',
    });
    final snesMfxSnap = await snesMfxSvc.loadForConsole('snes');
    expect(snesMfxSnap.settings.upscaleMode, 'metalfx');
    expect(snesMfxSnap.settings.hdrEnabled, isTrue);
    expect(snesMfxSnap.settings.frameInterp, 'auto');

    await pumpVideoScreen('snes', snesSvc);
    expect(find.text(t('fr', 'videoMetalBackend')), findsOneWidget);
    expect(find.byKey(const ValueKey('libretro-video-hdr-switch')), findsOneWidget);
    expect(find.byKey(const ValueKey('libretro-video-metalfx-switch')), findsOneWidget);
    expect(find.byKey(const ValueKey('fi_auto')), findsOneWidget);
    expect(find.byKey(const ValueKey('libretro-video-games-own')), findsNothing);

    expect(find.text(t('fr', 'videoColorSection'), skipOffstage: false), findsNothing);
    expect(find.text(t('fr', 'videoColorProfileOff'), skipOffstage: false), findsNothing);
    expect(find.text(t('fr', 'videoColorProfileGbaLcd'), skipOffstage: false), findsNothing);
    expect(find.text(t('fr', 'videoColorProfileGbaOled'), skipOffstage: false), findsNothing);
    expect(find.text(t('fr', 'videoColorProfileHandheldWarm'), skipOffstage: false), findsNothing);
    expect(find.byKey(const ValueKey('libretro-video-gamma-slider')), findsNothing);
    expect(find.byKey(const ValueKey('libretro-video-contrast-slider')), findsNothing);
    expect(find.byKey(const ValueKey('libretro-video-saturation-slider')), findsNothing);
    expect(find.text(t('fr', 'videoUpscaleSharp2d'), skipOffstage: false), findsNothing);
    expect(find.text(t('fr', 'videoUpscaleHd2d'), skipOffstage: false), findsNothing);

    await tester.tap(find.byKey(const ValueKey('libretro-video-metalfx-switch')));
    await settle(tester, () => snesStored[LibretroVideoSettings.keyUpscaleMode] == 'metalfx');
    expect(snesStored.containsKey(LibretroVideoSettings.keyGbaRenderScale), isFalse);

    await tester.tap(find.byKey(const ValueKey('libretro-video-metalfx-switch')));
    await settle(tester, () => snesStored[LibretroVideoSettings.keyUpscaleMode] == 'standard');
    expect(snesStored.containsKey(LibretroVideoSettings.keyGbaRenderScale), isFalse);
  });
}
