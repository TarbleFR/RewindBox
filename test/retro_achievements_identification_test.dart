import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/retro_achievements_game_info.dart';
import 'package:neostation/models/retro_achievements_session.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/repositories/retro_achievements_repository.dart';
import 'package:neostation/screens/game_screen/game_details_card/tabs/game_details_achievements_tab.dart';
import 'package:neostation/screens/game_screen/game_details_card/tabs/ra_identity_note.dart';
import 'package:neostation/services/archive_service.dart';
import 'package:neostation/services/ra_catalogue_service.dart';
import 'package:neostation/services/retro_achievements_helper.dart';
import 'package:neostation/services/retro_achievements_identity.dart';
import 'package:neostation/services/retro_achievements_service.dart';
import 'package:neostation/services/retro_achievements_session_service.dart';
import 'package:neostation/services/retroachievements_hash_service.dart';
import 'package:neostation/utils/optimized_md5_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/ra_dashboard_fixture.dart';

/// NEOSTATION_RA_IDENTIFICATION_V1 and NEOSTATION_RA_DISC_READER_V1 (Dart
/// side): the library hashes files with rcheevos on iOS, asks
/// RetroAchievements about hashes the bundled list does not know, remembers
/// what an emulator recognized at launch, and says how a game was matched.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/neostation/libretro-hash');
  const hashA = '0123456789abcdef0123456789abcdef';
  const hashB = 'fedcba9876543210fedcba9876543210';
  late Directory folder;
  late MemoryRetroAchievementsIdentityStore store;
  late List<MethodCall> nativeCalls;
  late List<http.Request> requests;
  String? nativeAnswer;

  GameModel game(String name, {String system = 'psx', String? raHash}) {
    final file = File('${folder.path}/$name')..writeAsBytesSync(List.filled(4096, 7));
    return GameModel(romname: name, realname: name, name: name.split('.').first, year: '', developer: '',
      publisher: '', genre: '', players: '', rating: 0, systemFolderName: system,
      romPath: file.path, raHash: raHash);
  }

  setUp(() {
    folder = Directory.systemTemp.createTempSync('ra-identity-');
    store = MemoryRetroAchievementsIdentityStore();
    nativeCalls = [];
    requests = [];
    nativeAnswer = hashA;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      nativeCalls.add(call);
      return nativeAnswer;
    });
    RetroAchievementsNativeHash.channelOverride = channel;
    RetroAchievementsNativeHash.availableOverride = true;
    RetroAchievementsHashService.identityStore = store;
    RetroAchievementsHashService.consoleIdOverride = (folder) async => folder == 'psx' ? 12 : null;
    RetroAchievementsHashService.bundledLookupOverride = (hash, console) async => null;
    RetroAchievementsHelper.storeOverride = store;
    RetroAchievementsHelper.bundledLookupOverride = (hash) async => null;
    RetroAchievementsHashLookup.clock = DateTime.now;
    RetroAchievementsHashLookup.clientOverride = MockClient((request) async {
      requests.add(request);
      final hash = request.bodyFields['m'];
      return http.Response(jsonEncode({'Success': true, 'GameID': hash == hashA ? 11234 : 0}), 200);
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    RetroAchievementsNativeHash.channelOverride = null;
    RetroAchievementsNativeHash.dolphinChannelOverride = null;
    RetroAchievementsNativeHash.availableOverride = null;
    RetroAchievementsHashService.identityStore = const SqlRetroAchievementsIdentityStore();
    RetroAchievementsHashService.consoleIdOverride = null;
    RetroAchievementsHashService.bundledLookupOverride = null;
    RetroAchievementsHelper.storeOverride = null;
    RetroAchievementsHelper.bundledLookupOverride = null;
    RetroAchievementsHelper.coreChoiceOverride = null;
    RetroAchievementsHelper.candidateLookupOverride = null;
    RetroAchievementsHashLookup.clientOverride = null;
    RetroAchievementsHashLookup.clock = DateTime.now;
    folder.deleteSync(recursive: true);
  });

  group('library hash through rcheevos (iOS)', () {
    test('a disc is hashed natively and an older Dart hash is recomputed once', () async {
      // The cached value was the whole-file MD5 of the older Dart code.
      final disc = game('Crash.chd', raHash: hashB);
      expect(await RetroAchievementsHashService.generateHashForGame(disc), hashA);
      expect(nativeCalls.single.method, 'retroAchievementsHash');
      expect(nativeCalls.single.arguments, {'path': disc.romPath, 'consoleId': 12});
      expect(store.roms[disc.romPath]!.algorithm, RetroAchievementsNativeHash.algorithm);
      // Second time: from the store, no new native call.
      expect(await RetroAchievementsHashService.generateHashForGame(disc), hashA);
      expect(nativeCalls, hasLength(1));
    });

    test('a file rcheevos cannot hash yields no hash, and nothing is stored', () async {
      nativeAnswer = null;
      final disc = game('Unknown.chd');
      expect(await RetroAchievementsHashService.generateHashForGame(disc), isNull);
      expect(store.roms, isEmpty);
      nativeAnswer = 'not-a-hash';
      expect(await RetroAchievementsHashService.generateHashForGame(disc), isNull);
    });

    test('GameCube and Wii discs hash through Dolphin bridge with fallback', () async {
      const dolphinChannel = MethodChannel('test/neostation/dolphin-hash');
      final dolphinCalls = <MethodCall>[];
      String? dolphinAnswer = hashA;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(dolphinChannel, (call) async {
        dolphinCalls.add(call);
        return dolphinAnswer;
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(dolphinChannel, null));
      RetroAchievementsNativeHash.dolphinChannelOverride = dolphinChannel;
      RetroAchievementsHashService.consoleIdOverride =
          (folder) async => folder == 'wii' ? 19 : (folder == 'gc' ? 16 : 12);

      final wiiGame = game('MarioKartWii.rvz', system: 'wii');
      expect(await RetroAchievementsHashService.generateHashForGame(wiiGame), hashA);
      expect(dolphinCalls.single.method, 'retroAchievementsHash');
      expect(dolphinCalls.single.arguments, {'path': wiiGame.romPath, 'consoleId': 19});
      expect(nativeCalls, isEmpty);

      // Fallback to libretro rcheevos if Dolphin returns null (e.g. plain GC ISO on older core).
      dolphinAnswer = null;
      nativeAnswer = hashB;
      final gcGame = game('Melee.iso', system: 'gc');
      expect(await RetroAchievementsHashService.generateHashForGame(gcGame), hashB);
      expect(dolphinCalls, hasLength(2));
      expect(nativeCalls.single.arguments, {'path': gcGame.romPath, 'consoleId': 16});
    });

    test('without the native hash (desktop), the cached Dart hash is kept', () async {
      RetroAchievementsNativeHash.availableOverride = false;
      final disc = game('Spyro.cue', raHash: hashB);
      expect(await RetroAchievementsHashService.generateHashForGame(disc), hashB);
      expect(nativeCalls, isEmpty);
    });

    test('PC Engine copier headers are skipped like rcheevos does', () async {
      final rom = List<int>.generate(8192, (i) => i % 251);
      final plain = File('${folder.path}/plain.pce')..writeAsBytesSync(rom);
      final headered = File('${folder.path}/headered.pce')
        ..writeAsBytesSync([...List.filled(512, 0xEE), ...rom]);
      final expected = crypto.md5.convert(rom).toString();
      expect(await OptimizedMd5Utils.calculatePceMd5(plain.path), expected);
      expect(await OptimizedMd5Utils.calculatePceMd5(headered.path), expected);
    });
  });

  group('RetroAchievements asked about unknown hashes', () {
    test('a known hash is asked once with no account data and cached', () async {
      expect(await RetroAchievementsHashLookup.resolve(hashA.toUpperCase(), store), 11234);
      expect(requests.single.url, RetroAchievementsHashLookup.endpoint);
      expect(requests.single.bodyFields, {'r': 'gameid', 'm': hashA});
      expect(requests.single.headers['User-Agent'], contains('NeoStation'));
      expect(await RetroAchievementsHashLookup.resolve(hashA, store), 11234);
      expect(requests, hasLength(1));
    });

    test('an unknown hash is cached for 3 days, a known one for 30', () async {
      var now = DateTime(2026, 11, 1);
      RetroAchievementsHashLookup.clock = () => now;
      expect(await RetroAchievementsHashLookup.resolve(hashB, store), 0);
      expect(await RetroAchievementsHashLookup.resolve(hashA, store), 11234);
      now = now.add(const Duration(days: 2));
      await RetroAchievementsHashLookup.resolve(hashB, store);
      await RetroAchievementsHashLookup.resolve(hashA, store);
      expect(requests, hasLength(2));
      now = now.add(const Duration(days: 2));
      await RetroAchievementsHashLookup.resolve(hashB, store);
      await RetroAchievementsHashLookup.resolve(hashA, store);
      expect(requests.map((r) => r.bodyFields['m']), [hashB, hashA, hashB]);
    });

    test('offline or server errors are not cached and ask again later', () async {
      var fail = true;
      RetroAchievementsHashLookup.clientOverride = MockClient((request) async {
        requests.add(request);
        if (fail) return http.Response('maintenance', 503);
        return http.Response(jsonEncode({'Success': true, 'GameID': 77}), 200);
      });
      expect(await RetroAchievementsHashLookup.resolve(hashA, store), isNull);
      expect(store.lookups, isEmpty);
      fail = false;
      expect(await RetroAchievementsHashLookup.resolve(hashA, store), 77);
      RetroAchievementsHashLookup.clientOverride = MockClient((_) async => throw const SocketException('offline'));
      expect(await RetroAchievementsHashLookup.resolve(hashB, store), isNull);
    });

    test('anything but an MD5 hash is never sent', () async {
      expect(await RetroAchievementsHashLookup.resolve('../etc/passwd', store), isNull);
      expect(await RetroAchievementsHashLookup.resolve('', store), isNull);
      expect(requests, isEmpty);
    });
  });

  group('identification order', () {
    test('learned at launch, then bundled list, then online', () async {
      final launched = game('Launched.chd');
      await store.saveGameId(launched.romPath!, 555, source: 'launch');
      final byLaunch = await RetroAchievementsHelper.fileIdentity(launched, hashA);
      expect(byLaunch!.match, RetroAchievementsMatch.launch);
      expect(byLaunch.gameId, 555);
      expect(requests, isEmpty);

      RetroAchievementsHelper.bundledLookupOverride = (hash) async => hash == hashB ? 42 : null;
      final bundled = await RetroAchievementsHelper.fileIdentity(game('Bundled.cue'), hashB);
      expect(bundled!.match, RetroAchievementsMatch.hash);
      expect(bundled.gameId, 42);
      expect(requests, isEmpty);

      final newer = game('Newer.chd');
      final online = await RetroAchievementsHelper.fileIdentity(newer, hashA);
      expect(online!.match, RetroAchievementsMatch.online);
      expect(online.gameId, 11234);
      expect(store.roms[newer.romPath]!.gameId, 11234);
      expect(store.roms[newer.romPath]!.source, 'online');
      expect(online.recognizedByFile, isTrue);
    });

    test('a different file at the same path does not reuse the launched game', () async {
      final replaced = game('Replaced.chd');
      await store.saveHash(replaced.romPath!, hashB, consoleId: 12, algorithm: 2);
      await store.saveGameId(replaced.romPath!, 555, source: 'launch');
      await store.saveHash(replaced.romPath!, hashA, consoleId: 12, algorithm: 2);
      final identity = await RetroAchievementsHelper.fileIdentity(replaced, hashA);
      expect(identity!.match, RetroAchievementsMatch.online);
    });

    test('an unknown file is reported with its hash', () async {
      expect(await RetroAchievementsHelper.fileIdentity(game('Hack.chd'), hashB), isNull);
      expect(await RetroAchievementsHelper.fileIdentity(game('NoHash.chd'), null), isNull);
    });
  });

  group('learned at launch', () {
    test('the launched file is remembered once the engine loads the set', () async {
      final learned = <(String, int)>[];
      final native = RANativeFixture(username: 'Alice');
      addTearDown(native.dispose);
      final service = RetroAchievementsSessionService(native: native.client,
        readPreferences: () async => const RetroAchievementsPreferences(enabled: true, migrationVersion: 1),
        writePreferences: (_) async {},
        gameIdentified: (path, id) async => learned.add((path, id)));
      addTearDown(service.dispose);
      await service.initialize();
      final launch = await service.prepareLaunch(engine: 'libretro', system: 'ps1', core: 'swanstation',
        language: 'fr', contentPath: '/games/Crash.chd');
      expect(launch['raSessionId'], 'fixture-session');
      // The path stays on the Dart side.
      final prepared = native.calls.lastWhere((call) => call.method == 'prepareSession');
      expect((prepared.arguments as Map).values, isNot(contains('/games/Crash.chd')));

      native.client.onSessionChanged!({'sessionId': 'fixture-session', 'engine': 'libretro',
        'enabled': true, 'supported': true, 'gameLoaded': false, 'gameId': 0});
      expect(learned, isEmpty);
      native.client.onSessionChanged!({'sessionId': 'other', 'engine': 'libretro',
        'enabled': true, 'supported': true, 'gameLoaded': true, 'gameId': 99});
      expect(learned, isEmpty);
      native.client.onSessionChanged!({'sessionId': 'fixture-session', 'engine': 'libretro',
        'enabled': true, 'supported': true, 'gameLoaded': true, 'gameId': 1234, 'active': true});
      native.client.onSessionChanged!({'sessionId': 'fixture-session', 'engine': 'libretro',
        'enabled': true, 'supported': true, 'gameLoaded': true, 'gameId': 1234, 'unlockedCount': 1});
      await Future<void>.delayed(Duration.zero);
      expect(learned, [('/games/Crash.chd', 1234)]);
      expect(service.session!.gameId, 1234);
    });
  });

  group('achievements tab note', () {
    final localization = FlutterLocalization.instance;
    setUpAll(() async {
      SharedPreferences.setMockInitialValues({});
      await localization.ensureInitialized();
    });

    Future<void> pump(WidgetTester tester, RetroAchievementsIdentity identity) async {
      localization.init(mapLocales: [MapLocale('fr', AppLocale.fr)], initLanguageCode: 'fr');
      localization.translate('fr');
      tester.view.physicalSize = const Size(852, 393);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ScreenUtilInit(designSize: const Size(640, 480),
        builder: (_, _) => MaterialApp(locale: const Locale('fr'),
          supportedLocales: localization.supportedLocales,
          localizationsDelegates: localization.localizationsDelegates,
          home: Scaffold(body: Center(child: RetroAchievementsIdentityNote(identity: identity))))));
      await tester.pumpAndSettle();
    }

    String fr(String key) => AppLocale.fr[key] as String;

    testWidgets('a file RetroAchievements does not know shows its hash to compare', (tester) async {
      await pump(tester, const RetroAchievementsIdentity(hash: hashB, match: RetroAchievementsMatch.none));
      expect(find.text(fr(AppLocale.raFileNotRecognized)), findsOneWidget);
      expect(find.text(fr(AppLocale.raFileNotRecognizedHelp)), findsOneWidget);
      expect(find.text(hashB), findsOneWidget);
      expect(find.byKey(const ValueKey('ra-identity-copy')), findsOneWidget);
      expect(find.byKey(const ValueKey('ra-identity-game-page')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a title-only match warns and links to the game page', (tester) async {
      await pump(tester, const RetroAchievementsIdentity(gameId: 1234, hash: hashB,
        match: RetroAchievementsMatch.name));
      expect(find.text(fr(AppLocale.raTitleOnlyMatch)), findsOneWidget);
      expect(find.byKey(const ValueKey('ra-identity-game-page')), findsOneWidget);
      expect(RetroAchievementsIdentityNote.gamePage(1234).toString(),
        'https://retroachievements.org/game/1234');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a recognized file shows nothing more', (tester) async {
      for (final match in [RetroAchievementsMatch.hash, RetroAchievementsMatch.online,
          RetroAchievementsMatch.launch]) {
        await pump(tester, RetroAchievementsIdentity(gameId: 1, hash: hashA, match: match));
        expect(find.byType(Text), findsNothing, reason: match.name);
      }
    });
  });

  test('ArchiveService extracts largest valid ROM off UI isolate and skips path traversal', () async {
    final workDir = Directory.systemTemp.createTempSync('ra-zip-extract-');
    try {
      final zipFile = File('${workDir.path}/game.zip');
      final archive = Archive()
        ..addFile(ArchiveFile('readme.txt', 5, utf8.encode('hello')))
        ..addFile(ArchiveFile('../escape.nds', 256, List<int>.filled(256, 0x77)))
        ..addFile(ArchiveFile('Game (EU).nds', 64, List<int>.filled(64, 0x42)));
      zipFile.writeAsBytesSync(ZipEncoder().encode(archive));

      final extractDir = Directory('${workDir.path}/out')..createSync();
      final extracted = await ArchiveService.extractZipForTesting(zipFile.path, extractDir.path);
      expect(extracted, isNotNull);
      expect(extracted!.endsWith('Game (EU).nds'), isTrue);
      expect(File(extracted).readAsBytesSync(), hasLength(64));
      expect(File('${workDir.path}/escape.nds').existsSync(), isFalse);
    } finally {
      workDir.deleteSync(recursive: true);
    }
  });

  group('enhanced recognition, catalogues, and hints', () {
    test('selective rehash upgrades unrecognized algorithm 2 cache but keeps recognized hash', () async {
      final unknown = game('Unknown.chd');
      await store.saveHash(unknown.romPath!, hashB, consoleId: 12, algorithm: 2);
      nativeAnswer = hashA;
      expect(await RetroAchievementsHashService.generateHashForGame(unknown), hashA);
      expect(nativeCalls, hasLength(1));
      expect(store.roms[unknown.romPath]!.algorithm, RetroAchievementsNativeHash.algorithm);

      final known = game('Known.chd');
      await store.saveHash(known.romPath!, hashB, consoleId: 12, algorithm: 2);
      await store.saveGameId(known.romPath!, 999, source: 'launch');
      expect(await RetroAchievementsHashService.generateHashForGame(known), hashB);
      expect(nativeCalls, hasLength(1));
    });

    test('forceRefresh bypasses cached negative lookup (0)', () async {
      expect(await RetroAchievementsHashLookup.resolve(hashB, store), 0);
      expect(requests, hasLength(1));
      expect(await RetroAchievementsHashLookup.resolve(hashB, store), 0);
      expect(requests, hasLength(1));

      RetroAchievementsHashLookup.clientOverride = MockClient((request) async {
        requests.add(request);
        return http.Response(jsonEncode({'Success': true, 'GameID': 4242}), 200);
      });
      expect(
        await RetroAchievementsHashLookup.resolve(hashB, store, forceRefresh: true),
        4242,
      );
      expect(requests, hasLength(2));
    });

    test('sister consoles map symmetrically for NES/FDS, DS/DSi, and PCE/PCE-CD', () {
      expect(RetroAchievementsService.relatedConsoleIds(7), containsAll([7, 81]));
      expect(RetroAchievementsService.relatedConsoleIds(81), containsAll([7, 81]));
      expect(RetroAchievementsService.relatedConsoleIds(18), containsAll([18, 78]));
      expect(RetroAchievementsService.relatedConsoleIds(78), containsAll([18, 78]));
      expect(RetroAchievementsService.relatedConsoleIds(8), containsAll([8, 76]));
      expect(RetroAchievementsService.relatedConsoleIds(76), containsAll([8, 76]));
    });

    test('manual link is preview-only and clearManualGameId restores auto lookup', () async {
      final rom = game('Manual.chd');
      await store.saveGameId(rom.romPath!, 777, source: 'manual');
      final manual = await RetroAchievementsHelper.fileIdentity(rom, hashB, online: false);
      expect(manual!.match, RetroAchievementsMatch.manual);
      expect(manual.gameId, 777);
      expect(manual.recognizedByFile, isFalse);
      expect(manual.matchedByTitleOnly, isTrue);

      await store.clearManualGameId(rom.romPath!);
      expect(await RetroAchievementsHelper.fileIdentity(rom, hashB, online: false), isNull);
    });

    test('Nestopia active hint and non-binding candidate work through identify()', () async {
      final nesSystem = SystemModel(
        folderName: 'nes',
        realName: 'NES',
        iconImage: '',
        color: '#ffffff',
      );
      final nes = game('Mario.nes', system: 'nes');
      RetroAchievementsHashService.consoleIdOverride = (folder) async => 7;
      RetroAchievementsHelper.candidateLookupOverride = (sys, title) async =>
          (gameId: 500, title: 'Super Mario Bros.', numAchievements: 10);
      RetroAchievementsHelper.coreChoiceOverride = (sys, rom) async => 'nestopia';

      final withNestopia = await RetroAchievementsHelper.identify(
        game: nes,
        summary: null,
        effectiveSystem: nesSystem,
      );
      expect(withNestopia.match, RetroAchievementsMatch.none);
      expect(withNestopia.recognizedByFile, isFalse);
      expect(withNestopia.nestopiaHint, isTrue);
      expect(withNestopia.candidateGameId, 500);
      expect(withNestopia.candidateTitle, 'Super Mario Bros.');

      RetroAchievementsHelper.coreChoiceOverride = (sys, rom) async => 'mesen';
      RetroAchievementsHelper.bundledLookupOverride = (hash) async => hash == hashA ? 500 : null;
      final withMesen = await RetroAchievementsHelper.identify(
        game: nes,
        summary: null,
        effectiveSystem: nesSystem,
      );
      expect(withMesen.gameId, 500);
      expect(withMesen.recognizedByFile, isTrue);
      expect(withMesen.nestopiaHint, isFalse);
    });

    test('RaCatalogueService paginates API_GetGameList and keeps local data on error', () async {
      final requestedOffsets = <String?>[];
      final replaced = <(int, int)>[];
      final page0 = List.generate(
        RaCatalogueService.pageSize,
        (i) => {
          'ID': i + 1,
          'Title': 'Game ${i + 1}',
          'ConsoleID': 12,
          'ConsoleName': 'PlayStation',
          'Hashes': [(i + 1).toRadixString(16).padLeft(32, '0')],
        },
      );
      final page1 = [
        {
          'ID': 9999,
          'Title': 'Final Game',
          'ConsoleID': 12,
          'ConsoleName': 'PlayStation',
          'Hashes': [hashA],
        },
      ];
      final service = RaCatalogueService(
        client: MockClient((req) async {
          requestedOffsets.add(req.url.queryParameters['o']);
          final offset = req.url.queryParameters['o'];
          return http.Response(jsonEncode(offset == '0' ? page0 : page1), 200);
        }),
        pace: () async {},
        loadConsoles: () async => const [RaLibraryConsoleSync(consoleId: 12)],
        replaceConsole: (consoleId, entries, _) async => replaced.add((consoleId, entries.length)),
      );
      final updated = await service.refresh(apiKey: 'TESTKEY1234567890TESTKEY12345678');
      expect(updated, 1);
      expect(requestedOffsets, ['0', '500']);
      expect(replaced, [(12, 501)]);

      final failingService = RaCatalogueService(
        client: MockClient((_) async => http.Response('error', 500)),
        pace: () async {},
        loadConsoles: () async => const [RaLibraryConsoleSync(consoleId: 12)],
        replaceConsole: (consoleId, entries, _) async => replaced.add((consoleId, entries.length)),
      );
      String? failure;
      final failedCount = await failingService.refresh(
        apiKey: 'TESTKEY1234567890TESTKEY12345678',
        onFailure: (err) => failure = err,
      );
      expect(failedCount, 0);
      expect(failure, contains('500'));
      expect(replaced, hasLength(1));
    });

    test('RetroAchievementsService.getGameHashes parses accepted MD5 entries', () async {
      final hashes = await RetroAchievementsService.getGameHashes(
        11234,
        apiKey: 'TESTKEY1234567890TESTKEY12345678',
        client: MockClient((req) async {
          expect(req.url.path, '/API/API_GetGameHashes.php');
          expect(req.url.queryParameters['i'], '11234');
          return http.Response(
            jsonEncode({
              'Results': [
                {'MD5': hashA.toUpperCase(), 'Name': 'Game (USA).chd', 'Labels': ['nointro']},
                {'MD5': hashB, 'Name': 'Game (EU).chd', 'Labels': []},
              ],
            }),
            200,
          );
        }),
      );
      expect(hashes, hasLength(2));
      expect(hashes.first.md5, hashA);
      expect(hashes.first.labels, ['nointro']);
    });

    test('ArchiveService extracts full cue+bin set and skips large non-ROM PDFs', () async {
      final workDir = Directory.systemTemp.createTempSync('ra-zip-disc-');
      try {
        final discZip = File('${workDir.path}/disc.zip');
        final discArchive = Archive()
          ..addFile(ArchiveFile('game.cue', 10, utf8.encode('FILE "game.bin" BINARY')))
          ..addFile(ArchiveFile('game.bin', 128, List<int>.filled(128, 0x11)));
        discZip.writeAsBytesSync(ZipEncoder().encode(discArchive));
        final outDisc = Directory('${workDir.path}/out_disc')..createSync();
        final pickedCue = await ArchiveService.extractZipForTesting(discZip.path, outDisc.path);
        expect(pickedCue, isNotNull);
        expect(pickedCue!.endsWith('game.cue'), isTrue);
        expect(File('${outDisc.path}/game.bin').existsSync(), isTrue);

        final romZip = File('${workDir.path}/rom.zip');
        final romArchive = Archive()
          ..addFile(ArchiveFile('manual.pdf', 512, List<int>.filled(512, 0x20)))
          ..addFile(ArchiveFile('game.gba', 64, List<int>.filled(64, 0x55)));
        romZip.writeAsBytesSync(ZipEncoder().encode(romArchive));
        final outRom = Directory('${workDir.path}/out_rom')..createSync();
        final pickedRom = await ArchiveService.extractZipForTesting(romZip.path, outRom.path);
        expect(pickedRom, isNotNull);
        expect(pickedRom!.endsWith('game.gba'), isTrue);
      } finally {
        workDir.deleteSync(recursive: true);
      }
    });

    test('title normalization folds accents, Roman numerals, serials, and ranks base games first', () {
      expect(
        RetroAchievementsRepository.normalizeSearchTitle('Astérix: Mega Madness (Europe)'),
        'asterix mega madness',
      );
      expect(
        RetroAchievementsRepository.normalizeSearchTitle('Pokémon: Édition Bleue (France)'),
        'pokemon edition bleue',
      );
      expect(
        RetroAchievementsRepository.normalizeSearchTitle('Crash Bandicoot III (PAL) [SCES-00344]'),
        'crash bandicoot 3',
      );
      expect(
        RetroAchievementsRepository.normalizeSearchTitle('Crash_Bandicoot_v1.1'),
        'crash bandicoot',
      );

      final entries = [
        const RaGameListEntry(
          gameId: 22475,
          title: '~Prototype~ Crash Bandicoot',
          consoleId: 12,
          consoleName: 'PlayStation',
          numAchievements: 96,
        ),
        const RaGameListEntry(
          gameId: 10434,
          title: 'Crash Bandicoot',
          consoleId: 12,
          consoleName: 'PlayStation',
          numAchievements: 46,
        ),
        const RaGameListEntry(
          gameId: 10432,
          title: 'Crash Bandicoot 2: Cortex Strikes Back',
          consoleId: 12,
          consoleName: 'PlayStation',
          numAchievements: 80,
        ),
        const RaGameListEntry(
          gameId: 18223,
          title: 'Astérix: Mega Madness',
          consoleId: 12,
          consoleName: 'PlayStation',
          numAchievements: 21,
        ),
      ];

      final crash = RetroAchievementsRepository.rankAndFilterTitleMatches(
        entries,
        'Crash Bandicoot (Europe) (EDC) [SCES-00344]',
      );
      expect(crash.first.gameId, 10434);

      final asterix = RetroAchievementsRepository.rankAndFilterTitleMatches(
        entries,
        'Asterix Maxi-Delirium',
      );
      expect(asterix.first.gameId, 18223);
    });

    test('hashFor falls back to effectiveSystem and forceRefresh triggers rehash', () async {
      final psxSystem = SystemModel(
        folderName: 'psx',
        realName: 'PlayStation',
        raId: '12',
        iconImage: '',
        color: '#ffffff',
      );
      final file = File('${folder.path}/Crash.chd')..writeAsBytesSync(List.filled(4096, 7));
      final noFolderGame = GameModel(
        romname: 'Crash.chd',
        realname: 'Crash Bandicoot',
        name: 'Crash Bandicoot',
        year: '',
        developer: '',
        publisher: '',
        genre: '',
        players: '',
        rating: 0,
        systemFolderName: null,
        romPath: file.path,
      );
      nativeAnswer = hashA;
      expect(
        await RetroAchievementsHelper.hashFor(noFolderGame, effectiveSystem: psxSystem),
        hashA,
      );
      expect(nativeCalls, hasLength(1));

      nativeAnswer = hashB;
      expect(
        await RetroAchievementsHelper.hashFor(
          noFolderGame,
          effectiveSystem: psxSystem,
          forceRefresh: true,
        ),
        hashB,
      );
      expect(nativeCalls, hasLength(2));
    });
  });

  group('compact achievements note & trophy navigation', () {
    final localization = FlutterLocalization.instance;
    setUpAll(() async {
      SharedPreferences.setMockInitialValues({});
      await localization.ensureInitialized();
      localization.init(mapLocales: [MapLocale('fr', AppLocale.fr)], initLanguageCode: 'fr');
      localization.translate('fr');
    });

    Achievement makeAch(int id, {required bool unlocked}) => Achievement(
      id: id,
      title: 'Trophy $id',
      description: 'Desc $id',
      points: 5,
      trueRatio: 10,
      badgeName: '0000$id',
      numAwarded: 10,
      numAwardedHardcore: 5,
      displayOrder: id,
      author: 'dev',
      authorUlid: 'ulid',
      dateCreated: '2026-01-01',
      dateModified: '2026-01-01',
      memAddr: '',
      dateEarned: unlocked ? '2026-12-01 12:00:00' : null,
    );

    testWidgets('empty note offers manual match even with no hash and no candidate', (tester) async {
      var tapped = false;
      tester.view.physicalSize = const Size(852, 393);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ScreenUtilInit(
        designSize: const Size(640, 480),
        builder: (_, _) => MaterialApp(
          locale: const Locale('fr'),
          supportedLocales: localization.supportedLocales,
          localizationsDelegates: localization.localizationsDelegates,
          home: Scaffold(
            body: Center(
              child: RetroAchievementsIdentityNote(
                identity: const RetroAchievementsIdentity(match: RetroAchievementsMatch.none),
                onPickManualMatch: () => tapped = true,
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final button = find.byKey(const ValueKey('ra-identity-manual-match'));
      expect(button, findsOneWidget);
      await tester.tap(button);
      expect(tapped, isTrue);
    });

    testWidgets('compact title-only strip stays short so trophy grid remains visible and filterable', (tester) async {
      final tabKey = GlobalKey<GameDetailsAchievementsTabState>();
      final info = GameInfoAndUserProgress(
        id: 11351,
        title: 'Azure Dreams',
        consoleId: 12,
        consoleName: 'PlayStation',
        numDistinctPlayers: 100,
        numDistinctPlayersCasual: 50,
        numDistinctPlayersHardcore: 50,
        numAchievements: 2,
        numAwardedToUser: 1,
        numAwardedToUserHardcore: 0,
        userCompletion: '50.00%',
        userCompletionHardcore: '0.00%',
        forumTopicId: 0,
        flags: 0,
        imageIcon: '',
        imageTitle: '',
        imageIngame: '',
        imageBoxArt: '',
        publisher: '',
        developer: '',
        genre: '',
        released: '',
        releasedAtGranularity: 'year',
        isFinal: true,
        richPresencePatch: '',
        achievements: {
          '1': makeAch(1, unlocked: true),
          '2': makeAch(2, unlocked: false),
        },
      );
      tester.view.physicalSize = const Size(852, 393);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(ScreenUtilInit(
        designSize: const Size(640, 480),
        builder: (_, _) => MaterialApp(
          locale: const Locale('fr'),
          supportedLocales: localization.supportedLocales,
          localizationsDelegates: localization.localizationsDelegates,
          home: Scaffold(
            body: Stack(
              children: [
                GameDetailsAchievementsTab(
                  key: tabKey,
                  gameInfo: info,
                  identity: const RetroAchievementsIdentity(
                    gameId: 11351,
                    hash: hashB,
                    match: RetroAchievementsMatch.name,
                  ),
                  isLoading: false,
                  onRefresh: () {},
                  onPickManualMatch: () {},
                  onExpand: () {},
                ),
              ],
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final stripHeight = tester.getSize(find.byKey(const ValueKey('ra-identity-compact-strip'))).height;
      final gridHeight = tester.getSize(find.byType(GridView)).height;
      expect(stripHeight, lessThan(48.0));
      expect(gridHeight, greaterThanOrEqualTo(100.0));
      expect(find.byKey(const ValueKey('ra-achievements-expand')), findsOneWidget);

      // Cycle filter to locked ("To unlock") and verify selection shows locked trophy.
      await tester.tap(find.byKey(const ValueKey('ra-achievements-filter')));
      await tester.pumpAndSettle();
      expect(find.text('Trophy 2'), findsOneWidget);
      expect(find.text('Trophy 1'), findsNothing);
    });
  });
}
