import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Locale;

import 'package:crypto/crypto.dart';
import 'package:external_folder_access/external_folder_access.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/s2arm_engine_locale.dart';
import 'package:neostation/l10n/switch2_library_locale.dart';
import 'package:neostation/l10n/switch2_settings_locale.dart';
import 'package:neostation/services/s2arm_internal_service.dart';
import 'package:neostation/services/s2arm_pso_catalog_service.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

/// The Switch 2 engine service maps the native error codes to localized messages and the native status to a runtime state,
/// and imports an export folder through a fake method channel. No native plugin runs here.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('neostation/s2arm_internal');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const en = Locale('en');
  const fr = Locale('fr');

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    S2ArmInternalService.availabilityForTesting = null;
  });

  group('error mapping', () {
    test('every native code resolves to its own localized message', () {
      const cases = <String, String>{
        'engineRestartRequired': 'restartRequired',
        'notExportFolder': 'notExportFolder',
        'exportInvalid': 'exportInvalid',
        'gameIdMismatch': 'exportInvalid',
        'gameUnsupported': 'gameUnsupported',
        'rewriterFailed': 'rewriterFailed',
        'prepareFailed': 'rewriterFailed',
        'storageError': 'storageError',
        'copyFailed': 'storageError',
        'insufficientSpace': 'insufficientSpace',
        'notEnoughSpace': 'insufficientSpace',
        'systemDataMissing': 'systemDataMissing',
        'engineChainMissing': 'engineChainMissing',
        'enginePresent': 'engineChainMissing',
        'jitUnavailable': 'jitUnavailable',
        'jitPairingRequired': 'jitUnavailable',
        'cancelled': 'cancelled',
        'unavailable': 'unavailable',
        'switch1EngineLoaded': 'switch1EngineLoaded',
        'nupInvalid': 'nupInvalid',
        'nupIo': 'storageError',
      };
      cases.forEach((code, key) {
        expect(S2ArmInternalService.messageKey(code), key, reason: code);
        expect(S2ArmInternalService.localizedError(en, {'code': code}), S2ArmEngineLocale.text(en, key));
        expect(S2ArmInternalService.localizedError(fr, {'error': code}), S2ArmEngineLocale.text(fr, key));
      });
    });

    test('the two restart messages name one engine each, with no ambiguity between them', () {
      // German writes the console in compounds ("Switch-2-Spiel", "Switch-1-Engine").
      final switch2 = RegExp(r'Switch[ -]2');
      final switch1 = RegExp(r'Switch[ -]1');
      for (final entry in S2ArmEngineLocale.values.entries) {
        final secondGame = entry.value['restartRequired']!;
        final switch1Loaded = entry.value['switch1EngineLoaded']!;
        expect(secondGame, isNot(equals(switch1Loaded)), reason: entry.key);
        for (final text in [secondGame, switch1Loaded]) {
          expect(text.contains('MeloNX'), isFalse, reason: '${entry.key}: the player sees consoles, not engine names');
          expect(switch2.hasMatch(text), isTrue, reason: '${entry.key}: both are about the Switch 2 engine');
        }
        expect(switch1.hasMatch(secondGame), isFalse, reason: '${entry.key}: a second Switch 2 launch is not about Switch 1');
        expect(secondGame.contains('Nintendo Switch'), isFalse, reason: entry.key);
        expect(switch1.hasMatch(switch1Loaded), isTrue, reason: '${entry.key}: says which engine blocks the launch');
      }
    });

    test('an unknown code falls back to the generic launch failure', () {
      expect(S2ArmInternalService.messageKey('somethingNew'), 'launchFailed');
      expect(S2ArmInternalService.localizedError(fr, {'error': 'somethingNew'}), S2ArmEngineLocale.text(fr, 'launchFailed'));
    });

    test('every locale carries every key used by the mapping', () {
      final keys = {
        for (final code in ['engineRestartRequired', 'notExportFolder', 'exportInvalid', 'gameUnsupported', 'rewriterFailed',
                            'storageError', 'insufficientSpace', 'systemDataMissing', 'engineChainMissing', 'jitUnavailable',
                            'cancelled', 'unsupportedDevice', 'unavailable', 'switch1EngineLoaded', 'nupInvalid', 'nupIo', 'x'])
          S2ArmInternalService.messageKey(code),
      };
      expect(S2ArmEngineLocale.values.length, 12);
      for (final entry in S2ArmEngineLocale.values.entries) {
        for (final key in keys) {
          expect(entry.value[key], isNotNull, reason: '${entry.key} is missing $key');
        }
      }
    });
  });

  group('availability', () {
    test('a non-iOS host is unsupported, and the testing override wins', () async {
      // defaultTargetPlatform is not iOS under the test host: availability() reports unsupportedPlatform.
      expect((await S2ArmInternalService.availability()).state, S2ArmRuntimeState.unsupportedPlatform);
      S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
      expect((await S2ArmInternalService.availability()).ready, isTrue);
      S2ArmInternalService.availabilityForTesting =
          const S2ArmRuntimeAvailability(S2ArmRuntimeState.engineMissing);
      expect((await S2ArmInternalService.availability()).state, S2ArmRuntimeState.engineMissing);
    });

    test('a native flag that arrives as 1 counts as true and 0 as false (IPA 727 sent its comparisons as C ints)', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      Map<String, Object?> report = const {};
      messenger.setMockMethodCallHandler(channel, (call) async => call.method == 'status' ? report : null);
      Future<S2ArmRuntimeState> stateFor(Map<String, Object?> value) async {
        report = value;
        S2ArmInternalService.availabilityForTesting = null;
        return (await S2ArmInternalService.availability()).state;
      }

      // What the 727 bridge sent with the engine, system data and helper present: the Consoles switch stayed off.
      const sent727 = <String, Object?>{'enginePresent': true, 'systemDataPresent': 1, 'helperPresent': 1, 'iosMajor': 26,
          'universalHandshake': true, 'available': 1, 'engineLoaded': 0};
      expect(await stateFor(sent727), S2ArmRuntimeState.ready);
      expect(await stateFor({...sent727, 'systemDataPresent': 0}), S2ArmRuntimeState.systemDataMissing);
      expect(await stateFor({...sent727, 'helperPresent': 0}), S2ArmRuntimeState.jitHelperMissing);
      expect(await stateFor({...sent727, 'available': 0}), S2ArmRuntimeState.unknown);
      // What the bridge sends now: BOOLs.
      const booleans = <String, Object?>{'enginePresent': true, 'systemDataPresent': true, 'helperPresent': true,
          'iosMajor': 26, 'universalHandshake': true, 'available': true};
      expect(await stateFor(booleans), S2ArmRuntimeState.ready);
      expect(await stateFor({...booleans, 'enginePresent': false}), S2ArmRuntimeState.engineMissing);
      expect(await stateFor({...booleans, 'universalHandshake': false, 'iosMajor': 18}), S2ArmRuntimeState.requiresIOS26);
      expect(
        await stateFor({...booleans, 'deviceSupported': false, 'deviceMachine': 'iPhone17,1', 'available': false}),
        S2ArmRuntimeState.unsupportedDevice,
      );
      expect(
        await stateFor({...booleans, 'deviceSupported': false, 'deviceMachine': 'iPhone16,2', 'iosMajor': 18, 'universalHandshake': false, 'available': false}),
        S2ArmRuntimeState.unsupportedDevice,
        reason: 'hardware floor is reported before the iOS 26 requirement',
      );
      expect(
        await stateFor({...booleans, 'deviceSupported': true, 'deviceMachine': 'iPhone17,2'}),
        S2ArmRuntimeState.ready,
      );
      expect(S2ArmInternalService.flag('1'), isFalse, reason: 'only true or a number');
      expect(S2ArmInternalService.flag(null), isFalse);
    });

    test('iPhone hardware floor allows iPhone 16 Pro Max (iPhone17,2) and newer only', () {
      for (final unsupported in const [
        'iPhone14,2', // iPhone 13 Pro
        'iPhone15,3', // iPhone 14 Pro Max
        'iPhone16,1', // iPhone 15 Pro
        'iPhone16,2', // iPhone 15 Pro Max
        'iPhone17,1', // iPhone 16 Pro
        'iPhone17,3', // iPhone 16
        'iPhone17,4', // iPhone 16 Plus
        'iPhone17,5', // iPhone 16e
        'iPhoneBad',
      ]) {
        expect(S2ArmInternalService.isSupportedDeviceMachine(unsupported), isFalse, reason: unsupported);
      }
      for (final supported in const [
        'iPhone17,2', // iPhone 16 Pro Max
        'iPhone18,1', // iPhone 17 Pro
        'iPhone18,2', // iPhone 17 Pro Max
        'iPhone18,3', // iPhone 17
        'iPhone18,4', // iPhone Air
        'iPhone19,1', // future generation
        'iPad16,6',   // iPad Pro unaffected
        'arm64',      // Simulator unaffected
      ]) {
        expect(S2ArmInternalService.isSupportedDeviceMachine(supported), isTrue, reason: supported);
      }
    });
  });

  group('import', () {
    late Directory temp;
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('s2arm-import-');
      S2ArmInternalService.documentsDirectory = () async => temp;
      S2ArmInternalService.freeBytes = (_) => 1 << 40;   // plenty of room
    });
    tearDown(() async {
      S2ArmInternalService.documentsDirectory = () async => temp;   // reset below
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    test('a folder detectExport rejects is refused, nothing is copied', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'detectExport') return {'success': false, 'code': 'notExportFolder'};
        return null;
      });
      final source = await Directory('${temp.path}/not-a-game').create();
      final result = await S2ArmInternalService.importFolderAt(source.path);
      expect(result.imported, 0);
      expect(result.items.single.reason, 'notExportFolder');
      final games = await S2ArmInternalService.gamesDirectory();
      expect(await games.list().isEmpty, isTrue);
    });

    test('a recognised export is staged and renamed into Games/<title>', () async {
      final source = await Directory('${temp.path}/export/base/exefs').create(recursive: true);
      await File('${source.path}/main').writeAsBytes(List<int>.filled(1024, 7));
      final exportDir = Directory('${temp.path}/export');
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'detectExport') {
          return {'success': true, 'exportDir': exportDir.path, 'gid': '0100ABCDEF000000', 'programId': '0100abcdef000000'};
        }
        if (call.method == 'gameInfo') return {'success': true, 'title': 'Test Game', 'titleId': '0100abcdef000000'};
        return null;
      });
      final progress = <double?>[];
      final result = await S2ArmInternalService.importFolderAt(exportDir.path, onProgress: (p) => progress.add(p.fraction));
      expect(result.imported, 1, reason: result.items.map((i) => i.reason).join(','));
      final imported = Directory(result.items.single.destination!);
      expect(await imported.exists(), isTrue);
      expect(imported.path.endsWith('Games/Test Game'), isTrue);
      expect(await File('${imported.path}/base/exefs/main').length(), 1024);
      final staging = await S2ArmInternalService.stagingDirectory();
      expect(await staging.exists(), isFalse, reason: 'staging is cleaned up');
    });

    group('space and clone (IPA 728: "not enough space" with about 68 GB available in Settings)', () {
      late Future<bool> Function(String from, String to) originalClone;
      late Future<int?> Function(String path) originalAvailable;
      late Directory exportDir;
      setUp(() async {
        originalClone = S2ArmInternalService.cloneTree;
        originalAvailable = S2ArmInternalService.availableBytes;
        final exefs = await Directory('${temp.path}/export/base/exefs').create(recursive: true);
        await File('${exefs.path}/main').writeAsBytes(List<int>.filled(4096, 7));
        exportDir = Directory('${temp.path}/export');
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'detectExport') {
            return {'success': true, 'exportDir': exportDir.path, 'gid': '0100ABCDEF000000', 'programId': '0100abcdef000000'};
          }
          if (call.method == 'gameInfo') return {'success': true, 'title': 'Test Game', 'titleId': '0100abcdef000000'};
          return null;
        });
      });
      tearDown(() {
        S2ArmInternalService.cloneTree = originalClone;
        S2ArmInternalService.availableBytes = originalAvailable;
      });

      Future<void> copyTree(Directory from, Directory to) async {
        await to.create(recursive: true);
        await for (final entry in from.list(followLinks: false)) {
          final target = path.join(to.path, path.basename(entry.path));
          if (entry is Directory) await copyTree(entry, Directory(target));
          if (entry is File) await entry.copy(target);
        }
      }

      test('a game on the same volume is cloned: no byte copy and no free space needed', () async {
        S2ArmInternalService.freeBytes = (_) => 0;
        S2ArmInternalService.availableBytes = (_) async => 0;
        final clones = <String>[];
        S2ArmInternalService.cloneTree = (from, to) async {
          expect(await Directory(to).exists(), isFalse, reason: 'clonefile needs a free destination');
          expect(await Directory(to).parent.exists(), isTrue, reason: 'and its parent');
          clones.add(from);
          await copyTree(Directory(from), Directory(to));   // stands for clonefile(2)
          return true;
        };
        final progress = <double?>[];
        final result = await S2ArmInternalService.importFolderAt(exportDir.path, onProgress: (p) => progress.add(p.fraction));
        expect(result.imported, 1, reason: result.items.map((i) => i.reason).join(','));
        expect(clones, [exportDir.path]);
        expect(await File('${result.items.single.destination}/base/exefs/main').length(), 4096);
        expect(progress.last, 1.0);
        expect(await (await S2ArmInternalService.stagingDirectory()).exists(), isFalse);
      });

      test('without a clone the copy checks the space iOS gives a task the user asked for, not statvfs', () async {
        S2ArmInternalService.cloneTree = (from, to) async {
          await Directory(to).create(recursive: true);   // a half-made clone is cleaned before the copy
          await File('$to/partial').writeAsString('x');
          return false;
        };
        S2ArmInternalService.freeBytes = (_) => 0;   // statvfs alone would refuse
        S2ArmInternalService.availableBytes = (_) async => 4096 + S2ArmInternalService.spaceMargin - 1;
        final refused = await S2ArmInternalService.importFolderAt(exportDir.path);
        expect(refused.items.single.reason, 'notEnoughSpace');
        S2ArmInternalService.availableBytes = (_) async => 1 << 40;
        final copied = await S2ArmInternalService.importFolderAt(exportDir.path);
        expect(copied.imported, 1, reason: copied.items.map((i) => i.reason).join(','));
        final destination = copied.items.single.destination!;
        expect(await File('$destination/base/exefs/main').length(), 4096);
        expect(await File('$destination/partial').exists(), isFalse);
      });

      test('off iOS the available space is the statvfs one', () async {
        S2ArmInternalService.freeBytes = (_) => 1234;
        expect(await originalAvailable(temp.path), 1234);
        expect(await originalClone(exportDir.path, '${temp.path}/clone'), isFalse);
      });
    });

    test('a folder that holds the game folder, or several games, imports each export below it', () async {
      Future<void> game(String folder, int bytes) async {
        final exefs = await Directory('$folder/base/exefs').create(recursive: true);
        await File('${exefs.path}/main.npdm').writeAsBytes(List<int>.filled(bytes, 3));
        await Directory('$folder/base/romfs').create(recursive: true);
      }
      final pack = '${temp.path}/Mario Kart World + Emulator';
      await game('$pack/Mario Kart World', 64);
      final batch = '${temp.path}/Two games';
      await game('$batch/A', 16);
      await game('$batch/sub/B', 32);
      await Directory('$batch/sub/B/base/exefs').rename('$batch/sub/B/exefs');
      await Directory('$batch/sub/B/base/romfs').rename('$batch/sub/B/romfs');
      await game('$batch/sub/B/updates/2', 8);
      await game('$batch/sub/B/dlc/0400000000000011', 8);
      messenger.setMockMethodCallHandler(channel, (call) async {
        final folder = (call.arguments as Map)['exportFolder'] as String;
        if (call.method == 'detectExport') {
          final root = folder == batch ? '$batch/A' : folder;
          if (!await File('$root/base/exefs/main.npdm').exists() && !await File('$root/exefs/main.npdm').exists()) {
            return {'success': false, 'code': 'notExportFolder'};
          }
          final gid = root.endsWith('/A') ? '0100000000000A00' : root.endsWith('/B') ? '0100000000000B00' : '0100ABCDEF000000';
          return {'success': true, 'exportDir': root, 'gid': gid, 'programId': gid.toLowerCase()};
        }
        if (call.method == 'gameInfo') return {'success': true, 'title': path.basename(folder)};
        return null;
      });
      final result = await S2ArmInternalService.importFolderAt(pack);
      expect(result.imported, 1, reason: result.items.map((i) => i.reason).join(','));
      expect(result.items.single.destination!.endsWith('Games/Mario Kart World'), isTrue);
      expect(await File('${result.items.single.destination}/base/exefs/main.npdm').length(), 64);
      final both = await S2ArmInternalService.importFolderAt(batch);
      expect(both.imported, 2);
      expect(both.items.map((i) => i.name).toList(), ['A', 'B']);
      final flat = both.items.last.destination!;
      expect(await File('$flat/exefs/main.npdm').length(), 32);
      expect(await File('$flat/updates/2/base/exefs/main.npdm').length(), 8);
      expect(await File('$flat/dlc/0400000000000011/base/exefs/main.npdm').length(), 8);
      final empty = await Directory('${temp.path}/Nothing/inside').create(recursive: true);
      final none = await S2ArmInternalService.importFolderAt(empty.parent.path);
      expect(none.imported, 0);
      expect(none.items.single.reason, 'notExportFolder');
    });

    test('a game iCloud has not downloaded says so, and a refusal carries the native diagnostic', () async {
      final exefs = await Directory('${temp.path}/Cloud/Game/base/exefs').create(recursive: true);
      await File('${exefs.path}/.main.npdm.icloud').writeAsBytes([1]);
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'detectExport') {
          return {'success': false, 'code': 'notExportFolder', 'diagnostic': 'needs base/exefs/main.npdm'};
        }
        return null;
      });
      final cloud = await S2ArmInternalService.importFolderAt('${temp.path}/Cloud');
      expect(cloud.items.single.reason, 'notDownloaded');
      expect(cloud.items.single.detail, 'needs base/exefs/main.npdm');
      expect(S2ArmInternalService.messageKey('notDownloaded'), 'notDownloaded');
      for (final code in S2ArmEngineLocale.values.keys) {
        expect(S2ArmEngineLocale.values[code]!['notDownloaded'], isNotEmpty, reason: code);
      }
      final plain = await Directory('${temp.path}/Plain/Game/base/exefs').create(recursive: true);
      await File('${plain.path}/main').writeAsBytes([1]);
      final refused = await S2ArmInternalService.importFolderAt('${temp.path}/Plain');
      expect(refused.items.single.reason, 'notExportFolder');
    });

    test('too little free space refuses the import before copying', () async {
      S2ArmInternalService.freeBytes = (_) => 1024;   // below the margin
      final source = await Directory('${temp.path}/export/base/exefs').create(recursive: true);
      await File('${source.path}/main').writeAsBytes(List<int>.filled(4096, 1));
      final exportDir = Directory('${temp.path}/export');
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'detectExport') return {'success': true, 'exportDir': exportDir.path, 'gid': '0100ABCDEF000000'};
        if (call.method == 'gameInfo') return {'success': true, 'title': 'Big Game'};
        return null;
      });
      final result = await S2ArmInternalService.importFolderAt(exportDir.path);
      expect(result.imported, 0);
      expect(result.items.single.reason, 'notEnoughSpace');
    });

    group('NUP containers', () {
      late File nup;
      late List<String> calls;
      setUp(() async {
        nup = File('${temp.path}/Inbox/Game.nup');
        await nup.create(recursive: true);
        calls = <String>[];
      });

      /// The native side as it answers a good container: inspect, expand (one progress event, then base/exefs/main.npdm
      /// in the output folder), the export check and the title.
      void fakeNative({Map<String, dynamic>? inspect, Map<String, dynamic>? expand, void Function()? duringExpand}) {
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          final arguments = call.arguments is Map ? Map<String, dynamic>.from(call.arguments as Map) : <String, dynamic>{};
          switch (call.method) {
            case 'inspectNup':
              return inspect ??
                  {'success': true, 'programId': '0100ABCDEF000000', 'bytes': 4096, 'updateVersion': 65536, 'dlcCount': 1, 'hasBase': true};
            case 'expandNup':
              duringExpand?.call();
              if (expand != null) return expand;
              final output = arguments['output'].toString();
              await messenger.handlePlatformMessage(
                  channel.name, channel.codec.encodeMethodCall(const MethodCall('nupProgress', {'done': 2048, 'total': 4096})), (_) {});
              final exefs = await Directory('$output/base/exefs').create(recursive: true);
              await File('${exefs.path}/main.npdm').writeAsBytes(List<int>.filled(64, 1));
              return {'success': true, 'programId': '0100ABCDEF000000', 'bytes': 4096};
            case 'detectExport':
              return {'success': true, 'exportDir': arguments['exportFolder'], 'gid': '0100ABCDEF000000'};
            case 'gameInfo':
              return {'success': true, 'title': 'Nup Game'};
          }
          return null;
        });
      }

      Future<bool> gamesEmpty() async => (await S2ArmInternalService.gamesDirectory()).list().isEmpty;

      test('a container is checked, expanded into staging and renamed into Games/<title>; the .nup stays', () async {
        fakeNative();
        final progress = <String>[];
        final result = await S2ArmInternalService.importNupAt([nup.path],
            onProgress: (p) => progress.add('${p.step} ${p.done}/${p.total}'));
        expect(result.imported, 1, reason: result.items.map((i) => '${i.reason} ${i.detail}').join(','));
        final imported = Directory(result.items.single.destination!);
        expect(imported.path.endsWith('Games/Nup Game'), isTrue, reason: imported.path);
        expect(await File('${imported.path}/base/exefs/main.npdm').exists(), isTrue);
        expect(progress, containsAllInOrder(['nup 0/4096', 'nup 2048/4096']));
        expect(calls, containsAllInOrder(['inspectNup', 'expandNup', 'detectExport', 'gameInfo']));
        expect(await (await S2ArmInternalService.stagingDirectory()).exists(), isFalse, reason: 'staging is cleaned up');
        expect(await nup.exists(), isTrue, reason: 'the container is read where it is, never moved or deleted');
      });

      test('a refused container carries its code and diagnostic, and nothing is expanded', () async {
        fakeNative(inspect: {'success': false, 'code': 'nupInvalid', 'diagnostic': 'table of contents SHA-256 mismatch'});
        final result = await S2ArmInternalService.importNupAt([nup.path]);
        expect(result.imported, 0);
        expect(result.items.single.reason, 'nupInvalid');
        expect(result.items.single.detail, contains('SHA-256'));
        expect(S2ArmInternalService.localizedError(en, result.items.single.reason), S2ArmEngineLocale.text(en, 'nupInvalid'));
        expect(calls, isNot(contains('expandNup')));
        expect(await gamesEmpty(), isTrue);
      });

      test('too little space for the expanded files refuses before expanding', () async {
        S2ArmInternalService.freeBytes = (_) => 4096 + S2ArmInternalService.spaceMargin - 1;
        fakeNative();
        final result = await S2ArmInternalService.importNupAt([nup.path]);
        expect(result.items.single.reason, 'notEnoughSpace');
        expect(calls, isNot(contains('expandNup')));
        expect(await gamesEmpty(), isTrue);
      });

      test('cancel stops the native expansion and imports nothing', () async {
        final control = S2ArmImportControl();
        fakeNative(expand: {'success': false, 'code': 'cancelled'}, duringExpand: control.cancel);
        final result = await S2ArmInternalService.importNupAt([nup.path, nup.path], control: control);
        await pumpEventQueue();
        expect(result.cancelled, isTrue);
        expect(result.imported, 0);
        expect(calls, contains('cancelNup'));
        expect(calls.where((method) => method == 'expandNup'), hasLength(1), reason: 'the second container is not started');
        expect(await gamesEmpty(), isTrue);
        expect(await (await S2ArmInternalService.stagingDirectory()).exists(), isFalse);
      });

      test('the folder item imports the .nup files of a folder that holds no export', () async {
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          final arguments = call.arguments is Map ? Map<String, dynamic>.from(call.arguments as Map) : <String, dynamic>{};
          if (call.method == 'detectExport') {
            final folder = arguments['exportFolder'].toString();
            return folder.contains('.importing')
                ? {'success': true, 'exportDir': folder, 'gid': '0100ABCDEF000000'}
                : {'success': false, 'code': 'notExportFolder'};
          }
          if (call.method == 'inspectNup') return {'success': true, 'bytes': 64};
          if (call.method == 'expandNup') {
            await Directory('${arguments['output']}/base/exefs').create(recursive: true);
            return {'success': true, 'bytes': 64};
          }
          if (call.method == 'gameInfo') return {'success': true, 'title': 'From Folder'};
          return null;
        });
        final result = await S2ArmInternalService.importFolderAt(nup.parent.path);
        expect(result.imported, 1, reason: result.items.map((i) => i.reason).join(','));
        expect(result.items.single.destination, endsWith('Games/From Folder'));
        expect(calls, contains('inspectNup'));
      });
    });
  });

  group('prepare and launch', () {
    test('prepare forwards progress events and returns the native map', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'prepareGame') {
          // Deliver one progress call back through the plugin's channel handler before returning.
          await messenger.handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(const MethodCall('prepareProgress', {'step': 'code', 'index': 1, 'count': 6, 'fraction': 0.5})),
            (_) {});
          return {'success': true, 'gid': '0100ABCDEF000000', 'imagesPath': '/x', 'moduleDir': '/m', 'gameData': '/g', 'docs': '/d'};
        }
        return null;
      });
      final steps = <String>[];
      final report = await S2ArmInternalService.prepare(exportFolder: '/export', onProgress: (p) => steps.add(p.name));
      expect(report['success'], isTrue);
      expect(report['gid'], '0100ABCDEF000000');
      expect(steps, contains('code'));
    });

    test('a PlatformException from launchGame becomes a localized failure', () async {
      S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'detectExport') return {'success': true, 'exportDir': '/export'};
        if (call.method == 'prepareGame') return {'success': true, 'gid': 'g', 'imagesPath': '/i', 'moduleDir': '/m', 'gameData': '/g', 'docs': '/d'};
        if (call.method == 'launchGame') throw PlatformException(code: 'engineRestartRequired', message: 'restart');
        return null;
      });
      final outcome = await S2ArmInternalService.launch('/export', pairingFilePath: '/pair');
      expect(outcome.success, isFalse);
      expect(S2ArmEngineLocale.text(en, S2ArmInternalService.messageKey(outcome.error)), S2ArmEngineLocale.text(en, 'restartRequired'));
    });
  });

  group('settings and launch arguments', () {
    const locales = ['en', 'fr', 'es', 'de', 'it', 'pt', 'ru', 'id', 'ja', 'ko', 'zh', 'zh_Hant'];

    test('the defaults are the documented ones', () {
      expect(S2ArmSettings.defaults.toMap(), {
        'resolutionScale': '1',
        'antiAliasing': 'None',
        'scalingFilter': 'Bilinear',
        'frameRateLimit': '0',
        'frameGeneration': false,
        'displayRate': 'auto',
        'frameInterpolation': false,
        'frameInterpolationAll': false,
        'shadowQuality': '1',
        'pipelineMode': 'fluid',
        'performanceProfile': 'balanced',
        'docked': false,
        'widescreen': true,
        'performanceOverlay': false,
        'gameLanguage': 'auto',
      });
      // The legacy frame interpolation keys stay valid and decide nothing: frame generation is off unless stored on.
      final legacy = S2ArmSettings.fromMap(const {'frameInterpolation': false, 'frameInterpolationAll': true});
      expect([legacy.frameGeneration, legacy.frameInterpolation, legacy.frameInterpolationAll], [false, false, true]);
      expect(S2ArmSettings.fromMap(const {'frameGeneration': true}).frameGeneration, isTrue);
      expect(S2ArmSettings.displayRates, ['auto', '60', '120']);
      expect(S2ArmSettings.fromMap(const {'displayRate': '90'}).displayRate, 'auto');
      expect(S2ArmSettings.fromMap(const {'displayRate': '120'}).displayRate, '120');
      expect(S2ArmSettings.fromMap(const {}), S2ArmSettings.defaults);
      expect(S2ArmSettings.fromMap(const {'antiAliasing': 'Bogus', 'docked': 'yes'}), S2ArmSettings.defaults);
      // A flag boxed from an Objective-C comparison arrives as a number.
      final numbers = S2ArmSettings.fromMap(const {'docked': 1, 'widescreen': 0, 'performanceOverlay': 1});
      expect([numbers.docked, numbers.widescreen, numbers.performanceOverlay], [true, false, true]);
    });

    test('30 fps is never offered and a stored 30 reads as no limit (engine patch 0319)', () {
      expect(S2ArmSettings.frameRateLimits, ['60', '120', '0']);
      expect(S2ArmSettings.frameRateLimits, isNot(contains('30')));
      expect(S2ArmSettings.defaults.frameRateLimit, '0');
      expect(S2ArmSettings.fromMap(const {'frameRateLimit': '30'}).frameRateLimit, '0');
      expect(S2ArmSettings.fromMap(const {'frameRateLimit': 30}).frameRateLimit, '0');
      expect(S2ArmSettings.fromMap(const {'frameRateLimit': '60'}).frameRateLimit, '60');
    });

    test('getSettings and setSettings round trip through the channel', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var stored = S2ArmSettings.defaults.toMap();
      Object? received;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getSettings') return stored;
        if (call.method == 'setSettings') {
          received = call.arguments;
          stored = {...stored, ...Map<String, Object?>.from(call.arguments as Map)};
          return stored;
        }
        return null;
      });
      final loaded = await S2ArmInternalService.loadSettings();
      expect(loaded, S2ArmSettings.defaults);
      final changed = loaded!.copyWith(resolutionScale: '0.5', frameRateLimit: '60', docked: true, gameLanguage: 'French');
      final saved = await S2ArmInternalService.saveSettings(changed);
      expect(received, changed.toMap());
      expect(saved, changed);
      expect(await S2ArmInternalService.loadSettings(), changed);
    });

    test('loadSettings is null off iOS and when the channel fails', () async {
      expect(await S2ArmInternalService.loadSettings(), isNull);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      messenger.setMockMethodCallHandler(channel, (call) async => throw PlatformException(code: 'x'));
      expect(await S2ArmInternalService.loadSettings(), isNull);
      expect(await S2ArmInternalService.saveSettings(S2ArmSettings.defaults), isNull);
    });

    test('a game settings profile: made from the global values, changed alone, removed (fake native store)', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const gid = '0400C3F00006E000';
      final global = S2ArmSettings.defaults.copyWith(resolutionScale: '0.75', docked: true).toMap();
      Map<String, Object?>? profile;
      final calls = <String>[];
      Map<String, Object?> reply(String id) => {'gid': id, 'custom': profile != null, 'settings': profile ?? global};
      messenger.setMockMethodCallHandler(channel, (call) async {
        final arguments = Map<String, Object?>.from(call.arguments as Map);
        calls.add('${call.method} ${arguments['gid']}');
        switch (call.method) {
          case 'getGameSettings':
            break;
          case 'createGameSettings':
            profile ??= Map<String, Object?>.from(global);
            break;
          case 'setGameSettings':
            if (profile != null) profile = {...profile!, ...Map<String, Object?>.from(arguments['settings'] as Map)};
            break;
          case 'removeGameSettings':
            profile = null;
            break;
          default:
            return null;
        }
        return reply(arguments['gid'] as String);
      });
      final first = await S2ArmInternalService.loadGameSettings(gid);
      expect(first, S2ArmGameSettings(custom: false, settings: S2ArmSettings.fromMap(global)));
      // Without a profile the global settings never change through the game calls.
      final refused = await S2ArmInternalService.saveGameSettings(gid, first!.settings.copyWith(frameRateLimit: '60'));
      expect(refused, first);
      final made = await S2ArmInternalService.customizeGameSettings(gid);
      expect(made, S2ArmGameSettings(custom: true, settings: S2ArmSettings.fromMap(global)));
      final changed = await S2ArmInternalService.saveGameSettings(gid, made!.settings.copyWith(frameRateLimit: '60', widescreen: false));
      expect(changed?.custom, isTrue);
      expect(changed?.settings.frameRateLimit, '60');
      expect(changed?.settings.widescreen, isFalse);
      expect(changed?.settings.resolutionScale, '0.75', reason: 'the profile started from the global values');
      expect(global['frameRateLimit'], '0', reason: 'the global settings are not touched');
      final back = await S2ArmInternalService.resetGameSettings(gid.toLowerCase());
      expect(back, S2ArmGameSettings(custom: false, settings: S2ArmSettings.fromMap(global)));
      expect(calls, [
        'getGameSettings $gid', 'setGameSettings $gid', 'createGameSettings $gid', 'setGameSettings $gid',
        'removeGameSettings $gid',
      ], reason: 'the title id goes to the native side in upper case');
    });

    test('game settings: no call for a value that is not a title id, null off iOS or when the channel fails', () async {
      expect(await S2ArmInternalService.loadGameSettings('0400C3F00006E000'), isNull);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls++;
        throw PlatformException(code: 'x');
      });
      expect(await S2ArmInternalService.loadGameSettings('mario'), isNull);
      expect(await S2ArmInternalService.customizeGameSettings('0400C3F00006E00'), isNull);
      expect(calls, 0);
      expect(await S2ArmInternalService.loadGameSettings('0400C3F00006E000'), isNull);
      expect(await S2ArmInternalService.resetGameSettings('0400C3F00006E000'), isNull);
      expect(calls, 2);
    });

    test('S2ArmGameSettings.fromMap reads a number as a flag and falls back to the defaults', () {
      expect(S2ArmGameSettings.fromMap(const {'custom': 1, 'settings': {'docked': true}}),
          S2ArmGameSettings(custom: true, settings: S2ArmSettings.defaults.copyWith(docked: true)));
      expect(S2ArmGameSettings.fromMap(const {}), const S2ArmGameSettings(custom: false, settings: S2ArmSettings.defaults));
    });

    test('gameIdFor is the title id the launch gives the engine, in upper case', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'detectExport') return null;
        final folder = (call.arguments as Map)['exportFolder'];
        if (folder == '/export') return {'success': true, 'exportDir': '/export', 'gid': '0400c3f00006e000'};
        if (folder == '/odd') return {'success': true, 'exportDir': '/odd', 'gid': 'g'};
        return {'success': false, 'code': 'notExportFolder'};
      });
      expect(await S2ArmInternalService.gameIdFor('/export'), '0400C3F00006E000');
      expect(await S2ArmInternalService.gameIdFor('/odd'), isNull);
      expect(await S2ArmInternalService.gameIdFor('/missing'), isNull);
    });

    test('launchGame receives uiLocale and the resolved menu strings', () async {
      S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
      Map<Object?, Object?>? arguments;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'detectExport') return {'success': true, 'exportDir': '/export'};
        if (call.method == 'prepareGame') return {'success': true, 'gid': 'g', 'imagesPath': '/i', 'moduleDir': '/m', 'gameData': '/g', 'docs': '/d'};
        if (call.method == 'launchGame') {
          arguments = call.arguments as Map<Object?, Object?>;
          return {'success': true};
        }
        return null;
      });
      final outcome = await S2ArmInternalService.launch('/export', pairingFilePath: '/pair');
      S2ArmInternalService.sessionRunningForTesting = false;
      expect(outcome.success, isTrue);
      final uiLocale = arguments!['uiLocale'] as String;
      expect(locales, contains(uiLocale));
      final strings = Map<String, String>.from(arguments!['menuStrings'] as Map);
      expect(strings['menu.quit'], Switch2SettingsLocale.menuStrings(uiLocale)['menu.quit']);
      expect(strings['menu.quit'], isNotEmpty);
      expect(strings.keys, contains('lang.French'));
    });
  });

  group('engine-absent wording', () {
    test('a build without the engine says it is not included, in every locale', () {
      for (final code in S2ArmEngineLocale.values.keys) {
        final locale = Locale(code == 'zh_Hant' ? 'zh' : code, code == 'zh_Hant' ? 'TW' : null);
        for (final key in ['engineChainMissing', 'systemDataMissing']) {
          final text = S2ArmEngineLocale.text(locale, key);
          expect(text.toLowerCase(), isNot(contains('reinstall')), reason: '$code $key');
          expect(text.toLowerCase(), isNot(contains('réinstall')), reason: '$code $key');
        }
      }
      expect(S2ArmEngineLocale.text(en, 'engineChainMissing'),
          'The Switch 2 engine (S2Arm) is not included in this version of RewindBox.');
    });
  });

  group('delete', () {
    late Directory temp;
    late Directory library;
    const gid = '0100ABCDEF000000';
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('s2arm-delete-');
      library = await Directory('${temp.path}/Library').create();
      S2ArmInternalService.documentsDirectory = () async => Directory('${temp.path}/Documents');
      S2ArmInternalService.libraryDirectory = () async => library;
      S2ArmInternalService.sessionRunningForTesting = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'detectExport') return {'success': true, 'exportDir': call.arguments['exportFolder'], 'gid': gid};
        return null;
      });
    });
    tearDown(() async {
      S2ArmInternalService.sessionRunningForTesting = false;
      S2ArmInternalService.documentsDirectory = getApplicationDocumentsDirectory;
      S2ArmInternalService.libraryDirectory = getLibraryDirectory;
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    Future<String> makeExport(String parent, String name) async {
      final exefs = await Directory('$parent/$name/base/exefs').create(recursive: true);
      final npdm = File('${exefs.path}/main.npdm');
      await npdm.writeAsBytes(const [1]);
      return npdm.path;
    }

    Future<void> makePrepared() async {
      await Directory('${library.path}/S2Arm/$gid/docs').create(recursive: true);
      await File('${library.path}/S2Arm/$gid/docs/save.bin').writeAsBytes(const [9]);
      await Directory('${library.path}/S2Arm/$gid/module').create(recursive: true);
      await File('${library.path}/S2Arm/$gid/module/image.dylib').writeAsBytes(const [8]);
      await File('${library.path}/S2Arm/$gid/pack.bin').writeAsBytes(const [7]);
    }

    test('an export inside Documents/S2Arm/Games is deleted; prepared data goes, saves stay', () async {
      final npdm = await makeExport('${temp.path}/Documents/S2Arm/Games', 'Test Game');
      await makePrepared();
      expect(await S2ArmInternalService.isInsideGames(npdm), isTrue);
      expect(await S2ArmInternalService.deleteGame(npdm), isTrue);
      expect(await Directory('${temp.path}/Documents/S2Arm/Games/Test Game').exists(), isFalse);
      expect(await File('${library.path}/S2Arm/$gid/docs/save.bin').exists(), isTrue);
      expect(await Directory('${library.path}/S2Arm/$gid/module').exists(), isFalse);
      expect(await File('${library.path}/S2Arm/$gid/pack.bin').exists(), isFalse);
    });

    test('a linked export outside the Games folder is left on disk', () async {
      final npdm = await makeExport('${temp.path}/Linked', 'Other Game');
      await makePrepared();
      expect(await S2ArmInternalService.isInsideGames(npdm), isFalse);
      expect(await S2ArmInternalService.deleteGame(npdm), isFalse);
      expect(await File(npdm).exists(), isTrue);
      expect(await File('${library.path}/S2Arm/$gid/pack.bin').exists(), isFalse);
      expect(await File('${library.path}/S2Arm/$gid/docs/save.bin').exists(), isTrue);
    });

    test('a sibling folder named like Games is not inside it', () async {
      final npdm = await makeExport('${temp.path}/Documents/S2Arm/Games-copy', 'Game');
      expect(await S2ArmInternalService.isInsideGames(npdm), isFalse);
    });

    test('a running or preparing game refuses the deletion and nothing is deleted', () async {
      final npdm = await makeExport('${temp.path}/Documents/S2Arm/Games', 'Busy Game');
      await makePrepared();
      S2ArmInternalService.sessionRunningForTesting = true;
      expect(S2ArmInternalService.busy, isTrue);
      await expectLater(
        S2ArmInternalService.deleteGame(npdm),
        throwsA(isA<S2ArmDeleteException>().having((e) => e.code, 'code', 'deleteBusy')),
      );
      expect(await File(npdm).exists(), isTrue);
      expect(await File('${library.path}/S2Arm/$gid/pack.bin').exists(), isTrue);
    });

    test('an export the engine does not recognise is still deleted, with no prepared data touched', () async {
      messenger.setMockMethodCallHandler(channel, (call) async => {'success': false, 'code': 'exportInvalid'});
      final npdm = await makeExport('${temp.path}/Documents/S2Arm/Games', 'Odd Game');
      await makePrepared();
      expect(await S2ArmInternalService.deleteGame(npdm), isTrue);
      expect(await File('${library.path}/S2Arm/$gid/pack.bin').exists(), isTrue);
    });

    test('when the native bridge accepts purgeDiscarded, large trees are moved aside in O(1) for background cleanup', () async {
      final purgeArgs = <List<String>>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'detectExport') {
          return {'success': true, 'exportDir': call.arguments['exportFolder'], 'gid': gid};
        }
        if (call.method == 'purgeDiscarded') {
          purgeArgs.add(List<String>.from(call.arguments['directories'] as List));
          return true;
        }
        return null;
      });
      final npdm = await makeExport('${temp.path}/Documents/S2Arm/Games', 'Large Game');
      await makePrepared();
      expect(await S2ArmInternalService.deleteGame(npdm), isTrue);
      expect(await Directory('${temp.path}/Documents/S2Arm/Games/Large Game').exists(), isFalse);
      expect(await Directory('${library.path}/S2Arm/$gid/module').exists(), isFalse);
      expect(await File('${library.path}/S2Arm/$gid/pack.bin').exists(), isFalse);
      expect(await File('${library.path}/S2Arm/$gid/docs/save.bin').exists(), isTrue);
      expect(purgeArgs, hasLength(1));
      expect(purgeArgs.single, containsAll([
        path.join(library.path, 'S2Arm', gid),
        path.join(temp.path, 'Documents', 'S2Arm'),
      ]));
      final discardedRoot = Directory('${temp.path}/Documents/S2Arm')
          .listSync()
          .where((e) => path.basename(e.path).startsWith('.discarded-delete-'));
      final discardedPrep = Directory('${library.path}/S2Arm/$gid')
          .listSync()
          .where((e) => path.basename(e.path).startsWith('.discarded-delete-'));
      expect(discardedRoot, hasLength(1));
      expect(discardedPrep, hasLength(1));
    });
  });

  group('saves', () {
    late Directory temp;
    const gid = '0100ABCDEF000000';
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('s2arm-saves-');
      S2ArmInternalService.documentsDirectory = () async => Directory('${temp.path}/Documents');
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'detectExport') {
          final folder = (call.arguments as Map)['exportFolder'] as String;
          if (folder.endsWith('not-a-game')) return {'success': false, 'code': 'notExportFolder'};
          return {'success': true, 'exportDir': folder, 'gid': gid, 'programId': gid.toLowerCase()};
        }
        if (call.method == 'gameInfo') return {'success': true, 'title': 'Test: Game', 'titleId': gid.toLowerCase()};
        return null;
      });
    });
    tearDown(() async {
      S2ArmInternalService.documentsDirectory = getApplicationDocumentsDirectory;
      S2ArmInternalService.sessionRunningForTesting = false;
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    Future<Directory> picked(String name, Map<String, int> files) async {
      final folder = await Directory('${temp.path}/picked/$name').create(recursive: true);
      for (final entry in files.entries) {
        final file = File('${folder.path}/${entry.key}');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(List<int>.filled(entry.value, 1));
      }
      return folder;
    }

    test('each game has one save folder in Documents/S2Arm/Saves, found again by its title id', () async {
      final folder = await S2ArmInternalService.saveFolderFor('/export');
      expect(folder, isNotNull);
      expect(folder!.path, '${temp.path}/Documents/S2Arm/Saves/Test Game [$gid]');
      expect(await folder.exists(), isTrue);
      final renamed = await folder.rename('${temp.path}/Documents/S2Arm/Saves/My save [$gid]');
      expect((await S2ArmInternalService.saveFolderFor('/export'))!.path, renamed.path);
      expect(await S2ArmInternalService.saveFolderFor('/not-a-game'), isNull);
    });

    test('an imported save is copied as picked; the previous one is kept as a backup', () async {
      final first = await picked('JKSV', {'Test Game/User - 2026.11.12 @ 10.00.00/save.bin': 64});
      final result = await S2ArmInternalService.importSaveAt('/export', first.path);
      expect(result.files, 1);
      expect(result.backup, isNull);
      expect(await File('${result.folder}/JKSV/Test Game/User - 2026.11.12 @ 10.00.00/save.bin').length(), 64);
      expect(await File('${result.folder}/.rewindbox-import-pending').exists(), isTrue);
      final second = await picked('0x0100abcdef000000 Test Game', {'2026-11-12/save.bin': 32, '2026-11-12/extra.bin': 8});
      final again = await S2ArmInternalService.importSaveAt('/export', second.path);
      expect(again.files, 2);
      expect(again.backup, '${result.folder} (backup)');
      expect(await File('${again.backup}/JKSV/Test Game/User - 2026.11.12 @ 10.00.00/save.bin').exists(), isTrue);
      expect(await Directory('${again.folder}/JKSV').exists(), isFalse, reason: 'the folder holds only the new save');
      expect(await File('${again.folder}/0x0100abcdef000000 Test Game/2026-11-12/save.bin').length(), 32);
      expect(await File('${again.folder}/.rewindbox-import-pending').exists(), isTrue);
    });

    test('an empty folder, the saves folder itself and a non-export are refused, nothing changes', () async {
      final empty = await Directory('${temp.path}/picked/empty').create(recursive: true);
      await expectLater(S2ArmInternalService.importSaveAt('/export', empty.path),
          throwsA(isA<S2ArmSaveException>().having((e) => e.code, 'code', 'saveEmpty')));
      final target = (await S2ArmInternalService.saveFolderFor('/export'))!;
      await File('${target.path}/kept.bin').writeAsBytes([1, 2, 3]);
      await expectLater(S2ArmInternalService.importSaveAt('/export', target.path),
          throwsA(isA<S2ArmSaveException>().having((e) => e.code, 'code', 'saveSameFolder')));
      await expectLater(S2ArmInternalService.importSaveAt('/export', (await S2ArmInternalService.savesDirectory()).path),
          throwsA(isA<S2ArmSaveException>().having((e) => e.code, 'code', 'saveSameFolder')));
      final save = await picked('save', {'a.bin': 4});
      await expectLater(S2ArmInternalService.importSaveAt('/not-a-game', save.path),
          throwsA(isA<S2ArmSaveException>().having((e) => e.code, 'code', 'saveNotExport')));
      expect(await File('${target.path}/kept.bin').readAsBytes(), [1, 2, 3]);
    });

    test('importing Play replaces the save in place and keeps the other save files', () async {
      final target = (await S2ArmInternalService.saveFolderFor('/export'))!;
      final account = File('${target.path}/save/play/account.sav');
      await account.create(recursive: true);
      await account.writeAsBytes([2]);
      await File('${target.path}/save/play/other.sav').writeAsBytes([3]);
      final device = File('${target.path}/save_device/device.sav');
      await device.create(recursive: true);
      await device.writeAsBytes([4]);
      final user = File('${target.path}/user');
      await user.writeAsString('1' * 32);

      final source = await picked('Play', {'account.sav': 8});
      final result = await S2ArmInternalService.importSaveAt('/export', source.path);
      expect(result.files, 1);
      expect(await account.readAsBytes(), List<int>.filled(8, 1));
      expect(await File('${target.path}/save/account.sav').exists(), isFalse);
      expect(await File('${target.path}/save/play/other.sav').readAsBytes(), [3]);
      expect(await device.readAsBytes(), [4]);
      expect(await user.readAsString(), '1' * 32);
      expect(await File('${result.backup}/save/play/account.sav').readAsBytes(), [2]);
      expect(await File('${target.path}/.rewindbox-import-pending').exists(), isTrue);
    });

    test('a numbered import follows the existing slot and save area', () async {
      final target = (await S2ArmInternalService.saveFolderFor('/export'))!;
      final progress = File('${target.path}/save_device/000/progress');
      await progress.create(recursive: true);
      await progress.writeAsBytes([2]);
      final source = await picked('000', {'progress': 8});
      final result = await S2ArmInternalService.importSaveAt('/export', source.path);
      expect(result.files, 1);
      expect(await progress.length(), 8);
      expect(await File('${target.path}/save/000/progress').exists(), isFalse);
      expect(await File('${result.backup}/save_device/000/progress').readAsBytes(), [2]);
    });

    test('a numbered wrapper is removed when the game already uses its files at the root', () async {
      final target = (await S2ArmInternalService.saveFolderFor('/export'))!;
      final progress = File('${target.path}/save/progress');
      await progress.create(recursive: true);
      await progress.writeAsBytes([2]);
      final source = await picked('000', {'progress': 8});
      await S2ArmInternalService.importSaveAt('/export', source.path);
      expect(await progress.length(), 8);
      expect(await Directory('${target.path}/save/000').exists(), isFalse);
    });

    test('the game a save names is read like the engine reads it', () async {
      final checkpoint = await picked('0x0100AAAA00000000 Other Game', {'2026-11-12/save.bin': 8});
      expect(await S2ArmInternalService.saveProgramId(checkpoint.path), '0100aaaa00000000');
      final yuzu = await picked('nand', {'0000000000000000/${'1' * 32}/0100BBBB00000000/save.bin': 8});
      expect(await S2ArmInternalService.saveProgramId(yuzu.path), '0100bbbb00000000');
      final ryujinx = await picked('ryujinx', {'0000000000000001/0/save.bin': 8});
      final meta = ByteData(0x40)..setUint64(0, 0x0100CCCC00000000, Endian.little)..setUint8(0x20, 1);
      await File('${ryujinx.path}/0000000000000001/ExtraData0').writeAsBytes(meta.buffer.asUint8List());
      expect(await S2ArmInternalService.saveProgramId(ryujinx.path), '0100cccc00000000');
      final jksv = await picked('JKSV', {'Some Game/User - 2026.11.12 @ 10.00.00/save.bin': 8});
      expect(await S2ArmInternalService.saveProgramId(jksv.path), isNull, reason: 'JKSV names no game');
      final both = await picked('both', {'0x0100AAAA00000000 A/x/save.bin': 1, '0x0100DDDD00000000 B/x/save.bin': 1});
      expect(await S2ArmInternalService.saveProgramId(both.path), isNull, reason: 'two games: let the engine decide');
    });

    test('a save of another library game goes to that game, a save of a game not in the library to its own folder', () async {
      final other = await Directory('${temp.path}/Documents/S2Arm/Games/Other Game').create(recursive: true);
      messenger.setMockMethodCallHandler(channel, (call) async {
        final folder = (call.arguments as Map)['exportFolder'] as String;
        if (call.method == 'detectExport') {
          final id = folder == other.path ? '0100AAAA00000000' : gid;
          return {'success': true, 'exportDir': folder, 'gid': id, 'programId': id.toLowerCase()};
        }
        if (call.method == 'gameInfo') return {'success': true, 'title': folder == other.path ? 'Other Game' : 'Test Game'};
        return null;
      });
      final save = await picked('0x0100AAAA00000000 Other Game', {'2026-11-12/save.bin': 8});
      final result = await S2ArmInternalService.importSaveAt('/export', save.path);
      expect(result.redirectedTo, '0100AAAA00000000');
      expect(result.redirectedTitle, 'Other Game');
      expect(result.folder, '${temp.path}/Documents/S2Arm/Saves/Other Game [0100AAAA00000000]');
      expect(await File('${result.folder}/0x0100AAAA00000000 Other Game/2026-11-12/save.bin').exists(), isTrue);
      final ownFolder = Directory('${temp.path}/Documents/S2Arm/Saves/Test Game [$gid]');
      expect(await ownFolder.exists(), isFalse, reason: 'the selected game is untouched');

      final missing = await picked('0x0100EEEE00000000 Missing', {'x/save.bin': 8});
      final away = await S2ArmInternalService.importSaveAt('/export', missing.path);
      expect(away.redirectedTo, '0100EEEE00000000');
      expect(away.redirectedTitle, isNull);
      expect(away.folder, '${temp.path}/Documents/S2Arm/Saves/Switch 2 [0100EEEE00000000]');
    });

    test("a save that names the selected game, or no game, stays with the selected game", () async {
      final mine = await picked('0x${gid.toLowerCase()} Test Game', {'x/save.bin': 8});
      final result = await S2ArmInternalService.importSaveAt('/export', mine.path);
      expect(result.redirectedTo, isNull);
      expect(result.folder, '${temp.path}/Documents/S2Arm/Saves/Test Game [$gid]');
    });

    test('a launch is refused before preparing when the Switch 1 engine is loaded, or when a Switch 2 game already ran', () async {
      S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
      final calls = <String>[];
      Map<String, Object?> state = {'available': true, 'melonxCoreLoaded': true, 'engineLoaded': false};
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'status') return state;
        return null;
      });
      final refused = await S2ArmInternalService.launch('/export', pairingFilePath: '/pair');
      expect(refused.success, isFalse);
      expect(refused.error, 'switch1EngineLoaded');
      expect(calls, isNot(contains('prepareGame')), reason: 'no long preparation that cannot launch');
      expect(S2ArmInternalService.localizedError(fr, {'error': refused.error}), S2ArmEngineLocale.text(fr, 'switch1EngineLoaded'));
      state = {'available': true, 'melonxCoreLoaded': 0, 'engineLoaded': 1};
      final again = await S2ArmInternalService.launch('/export', pairingFilePath: '/pair');
      expect(again.error, 'engineRestartRequired');
      expect(calls, isNot(contains('prepareGame')));
    });

    test('the game the player quit resumes in the same session; another Switch 2 game still needs a restart', () async {
      S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
      final calls = <String>[];
      var parkedId = gid.toLowerCase();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'status':
            return {'available': true, 'melonxCoreLoaded': 0, 'engineLoaded': 1, 'parkedGameId': parkedId};
          case 'detectExport':
            return {'success': true, 'exportDir': '/export', 'gid': gid};
          case 'prepareGame':
            return {'success': true, 'gid': gid, 'reused': true, 'imagesPath': '/i', 'moduleDir': '/m', 'gameData': '/g', 'docs': '/d'};
          case 'launchGame':
            await messenger.handlePlatformMessage(
              channel.name,
              channel.codec.encodeMethodCall(const MethodCall(
                'sessionEnded', {'code': 0, 'reason': 'quit', 'parked': true},
              )),
              (_) {},
            );
            return {'success': true, 'gid': gid, 'stage': 'running', 'resumed': true};
        }
        return null;
      });
      final resumed = await S2ArmInternalService.launch('/export', pairingFilePath: '/pair');
      expect(resumed.success, isTrue, reason: 'the parked game (title id compared without case) resumes');
      expect(calls, containsAllInOrder(['status', 'detectExport', 'prepareGame', 'launchGame']));
      expect(S2ArmInternalService.sessionRunning, isFalse, reason: 'an early close survives the pending launch reply');

      calls.clear();
      parkedId = '0100AAAA00000000';
      final other = await S2ArmInternalService.launch('/export', pairingFilePath: '/pair');
      expect(other.error, 'engineRestartRequired');
      expect(calls, isNot(contains('prepareGame')), reason: 'no preparation for a game that cannot start now');

      calls.clear();
      parkedId = '';
      final ended = await S2ArmInternalService.launch('/export', pairingFilePath: '/pair');
      expect(ended.error, 'engineRestartRequired');
      expect(calls, isNot(contains('detectExport')), reason: 'nothing is parked: refused before reading the export');
    });

    test('retrying an interrupted graphics launch admits only the same unconfigured game', () async {
      S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
      var retryId = '';
      var selected = gid;
      var engineLoaded = false;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'status':
            return {'available': true, 'engineLoaded': engineLoaded, 'retryGameId': retryId};
          case 'detectExport':
            return {'success': true, 'exportDir': '/export', 'gid': selected};
          case 'prepareGame':
            return {'success': true, 'gid': gid, 'reused': true,
                    'imagesPath': '/i', 'moduleDir': '/m', 'gameData': '/g', 'docs': '/d'};
          case 'launchGame':
            if (!engineLoaded) {
              engineLoaded = true;
              retryId = gid;
              return {'success': false, 'error': 'cancelled'};
            }
            retryId = '';
            await messenger.handlePlatformMessage(channel.name,
              channel.codec.encodeMethodCall(const MethodCall('sessionEnded', {'code': 0, 'reason': 'quit'})), (_) {});
            return {'success': true, 'gid': gid, 'stage': 'running'};
        }
        return null;
      });
      expect((await S2ArmInternalService.launch('/export', pairingFilePath: '/pair')).error, 'cancelled');
      expect(calls, containsAllInOrder(['status', 'detectExport', 'prepareGame', 'launchGame']));
      calls.clear();
      selected = '0100AAAA00000000';
      expect((await S2ArmInternalService.launch('/export', pairingFilePath: '/pair')).error, 'engineRestartRequired');
      expect(calls, isNot(contains('prepareGame')));
      selected = gid;
      calls.clear();
      expect((await S2ArmInternalService.launch('/export', pairingFilePath: '/pair')).success, isTrue);
      expect(calls, containsAllInOrder(['status', 'detectExport', 'prepareGame', 'launchGame']));
      expect((await S2ArmInternalService.launch('/export', pairingFilePath: '/pair')).error, 'engineRestartRequired');
    });

    test('the native refusal of the Switch 1 engine keeps its own code up to the message', () async {
      S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
      // The Switch 1 engine loaded between the status check and the native launch: the plugin answers itself.
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'status':
            return {'available': true, 'melonxCoreLoaded': 0, 'engineLoaded': 0};
          case 'detectExport':
            return {'success': true, 'exportDir': '/export', 'gid': gid};
          case 'prepareGame':
            return {'success': true, 'gid': gid, 'imagesPath': '/i', 'moduleDir': '/m', 'gameData': '/g', 'docs': '/d'};
          case 'launchGame':
            return {'success': false, 'error': 'switch1EngineLoaded', 'diagnostic': 'The Switch 1 engine ran'};
        }
        return null;
      });
      final refused = await S2ArmInternalService.launch('/export', pairingFilePath: '/pair');
      expect(refused.error, 'switch1EngineLoaded');
      // The launch route shows 'S2Arm: <error>\n<detail>' as the failure dialog's technical details.
      expect('${refused.error}\n${refused.detail}'.toLowerCase(), isNot(contains('melonx')));
      expect(S2ArmInternalService.localizedError(fr, {'error': refused.error}), S2ArmEngineLocale.text(fr, 'switch1EngineLoaded'));
      expect(S2ArmInternalService.localizedError(fr, {'error': refused.error}),
          isNot(S2ArmEngineLocale.text(fr, 'restartRequired')));
    });

    test('the preparation shows the code-stage module and says when it reused a finished one', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'prepareGame') {
          await messenger.handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(const MethodCall(
                'prepareProgress', {'step': 'code', 'index': 1, 'count': 6, 'fraction': 0.5, 'detail': 'main'})),
            (_) {},
          );
          await messenger.handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(const MethodCall(
                'prepareProgress', {'step': 'caps', 'index': 2, 'count': 6, 'fraction': 0.0, 'detail': ''})),
            (_) {},
          );
          return {'success': true, 'gid': gid, 'reused': true, 'durationsMs': <String, Object?>{}, 'sizes': <String, Object?>{}};
        }
        return null;
      });
      final seen = <String>[];
      final fractions = <double?>[];
      final result = await S2ArmInternalService.prepare(exportFolder: '/export', onProgress: (p) {
        seen.add(p.name);
        fractions.add(p.fraction);
      });
      expect(result['reused'], isTrue);
      expect(seen, ['code · main', 'caps']);
      expect(fractions.first, closeTo(0.5, 1e-9));
    });

    test('the code stage reports its pass and counts, and the whole preparation is one weighted bar', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'prepareGame') {
          for (final event in const [
            {'step': 'unpack', 'index': 0, 'count': 6, 'fraction': 1.0, 'detail': ''},
            {'step': 'code', 'index': 1, 'count': 6, 'fraction': 0.25, 'detail': 'main', 'phase': 'analyze', 'attempt': 1,
             'done': 1234, 'total': 5678},
            {'step': 'code', 'index': 1, 'count': 6, 'fraction': 0.5, 'detail': 'main', 'phase': 'generate', 'attempt': 2,
             'done': 40, 'total': 90},
            {'step': 'pack', 'index': 5, 'count': 6, 'fraction': 0.5, 'detail': ''},
          ]) {
            await messenger.handlePlatformMessage(
                channel.name, channel.codec.encodeMethodCall(MethodCall('prepareProgress', event)), (_) {});
          }
          return {'success': true, 'gid': gid, 'durationsMs': <String, Object?>{}, 'sizes': <String, Object?>{}};
        }
        return null;
      });
      final seen = <S2ArmImportProgress>[];
      await S2ArmInternalService.prepare(exportFolder: '/export', onProgress: seen.add);
      expect(seen.map((p) => p.step), ['unpack', 'code', 'code', 'pack']);
      final analyze = seen[1];
      expect([analyze.part, analyze.phase, analyze.attempt, analyze.unitsDone, analyze.unitsTotal], ['main', 'analyze', 1, 1234, 5678]);
      expect(seen[2].attempt, 2);
      // unpack 4 %, code 80 %, caps and direct 2 % each, module 6 %, pack 6 %.
      expect(seen.map((p) => p.overall), [closeTo(0.04, 1e-9), closeTo(0.24, 1e-9), closeTo(0.44, 1e-9), closeTo(0.97, 1e-9)]);
      expect(seen.map((p) => p.overall!).toList(), orderedEquals([...seen.map((p) => p.overall!)]..sort()));
      expect(S2ArmInternalService.preparationOverall('done', 0), 1);
      expect(S2ArmInternalService.preparationOverall('unknown', 0.5), isNull);
      expect(S2ArmInternalService.preparationSteps.fold<double>(0, (sum, step) => sum + step.value), closeTo(1, 1e-9));
    });

    test('no import while a Switch 2 game runs', () async {
      S2ArmInternalService.sessionRunningForTesting = true;
      await expectLater(S2ArmInternalService.importSave('/export'),
          throwsA(isA<S2ArmSaveException>().having((e) => e.code, 'code', 'saveGameRunning')));
      await expectLater(S2ArmInternalService.importSave(null),
          throwsA(isA<S2ArmSaveException>().having((e) => e.code, 'code', 'saveGameRunning')));
    });

    group('with no game selected', () {
      const pickerChannel = MethodChannel('neostation/external_folder_access');
      late Directory other;
      String? pickedPath;
      setUp(() async {
        other = await Directory('${temp.path}/Documents/S2Arm/Games/Other Game').create(recursive: true);
        messenger.setMockMethodCallHandler(channel, (call) async {
          final arguments = call.arguments as Map;
          if (call.method == 'detectExport') {
            final folder = arguments['exportFolder'] as String;
            final id = folder == other.path ? '0100AAAA00000000' : gid;
            return {'success': true, 'exportDir': folder, 'gid': id, 'programId': id.toLowerCase()};
          }
          if (call.method == 'gameInfo') {
            return {'success': true, 'title': arguments['exportFolder'] == other.path ? 'Other Game' : 'Test Game'};
          }
          return null;
        });
        ExternalFolderAccess.debugIsIosOverride = true;
        messenger.setMockMethodCallHandler(pickerChannel, (call) async => pickedPath);
      });
      tearDown(() {
        ExternalFolderAccess.debugIsIosOverride = null;
        messenger.setMockMethodCallHandler(pickerChannel, null);
        pickedPath = null;
      });

      test('the library games a save can go to, by title', () async {
        await Directory('${temp.path}/Documents/S2Arm/Games/A Game').create(recursive: true);
        final games = await S2ArmInternalService.libraryGames();
        expect(games.map((game) => game.title), ['Other Game', 'Test Game']);
        expect(games.first.gid, '0100aaaa00000000');
        expect(games.first.exportFolder, other.path);
      });

      test('a save that names its game goes to that game, in the library or not', () async {
        final save = await picked('0x0100AAAA00000000 Other Game', {'2026-11-12/save.bin': 8});
        final result = await S2ArmInternalService.importSaveAt(null, save.path);
        expect(result.redirectedTo, '0100AAAA00000000');
        expect(result.redirectedTitle, 'Other Game');
        expect(result.folder, '${temp.path}/Documents/S2Arm/Saves/Other Game [0100AAAA00000000]');
        expect(await File('${result.folder}/0x0100AAAA00000000 Other Game/2026-11-12/save.bin').exists(), isTrue);

        final missing = await picked('0x0100EEEE00000000 Missing', {'x/save.bin': 8});
        final away = await S2ArmInternalService.importSaveAt(null, missing.path);
        expect(away.redirectedTo, '0100EEEE00000000');
        expect(away.redirectedTitle, isNull);
        expect(away.folder, '${temp.path}/Documents/S2Arm/Saves/Switch 2 [0100EEEE00000000]');
      });

      test('a save that names no game goes to the game the player chooses', () async {
        final jksv = await picked('JKSV', {'Other Game/User - 2026.11.12 @ 10.00.00/save.bin': 8});
        await expectLater(S2ArmInternalService.importSaveAt(null, jksv.path),
            throwsA(isA<S2ArmSaveException>().having((e) => e.code, 'code', 'saveNoGame')));
        pickedPath = jksv.path;
        List<String>? offered;
        final result = await S2ArmInternalService.importSave(null, chooseGame: (games) async {
          offered = games.map((game) => game.title).toList();
          return games.firstWhere((game) => game.title == 'Other Game');
        });
        expect(offered, ['Other Game']);
        expect(result, isNotNull);
        expect(result!.redirectedTo, isNull);
        expect(result.folder, '${temp.path}/Documents/S2Arm/Saves/Other Game [0100AAAA00000000]');
        expect(await File('${result.folder}/JKSV/Other Game/User - 2026.11.12 @ 10.00.00/save.bin').exists(), isTrue);
        expect(await Directory('${temp.path}/Documents/S2Arm/Saves/Test Game [$gid]').exists(), isFalse);
      });

      test('a save that names no game is not imported when the choice is dismissed, or impossible', () async {
        final jksv = await picked('JKSV', {'Other Game/User - 2026.11.12 @ 10.00.00/save.bin': 8});
        pickedPath = jksv.path;
        expect(await S2ArmInternalService.importSave(null, chooseGame: (games) async => null), isNull);
        await expectLater(S2ArmInternalService.importSave(null),
            throwsA(isA<S2ArmSaveException>().having((e) => e.code, 'code', 'saveNoGame')));
        await other.delete(recursive: true);
        await expectLater(S2ArmInternalService.importSave(null, chooseGame: (games) async => fail('no game to offer')),
            throwsA(isA<S2ArmSaveException>().having((e) => e.code, 'code', 'saveNoGame')));
        final saves = Directory('${temp.path}/Documents/S2Arm/Saves');
        expect(await saves.exists() ? await saves.list().isEmpty : true, isTrue, reason: 'nothing was copied');
      });

      test('a dismissed picker imports nothing', () async {
        expect(await S2ArmInternalService.importSave(null, chooseGame: (games) async => fail('not asked')), isNull);
      });

      test('"Open the saves folder" opens Documents/S2Arm/Saves', () async {
        String? opened;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'openFolder') opened = (call.arguments as Map)['path'] as String;
          return true;
        });
        expect(await S2ArmInternalService.openSaveFolder(null), isTrue);
        expect(opened, '${temp.path}/Documents/S2Arm/Saves');
        expect(await Directory(opened!).exists(), isTrue);
      });
    });

    test('launchGame receives the game save folder', () async {
      S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
      Map<Object?, Object?>? arguments;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'detectExport') return {'success': true, 'exportDir': '/export', 'gid': gid};
        if (call.method == 'gameInfo') return {'success': true, 'title': 'Test Game'};
        if (call.method == 'prepareGame') return {'success': true, 'gid': gid, 'imagesPath': '/i', 'moduleDir': '/m', 'gameData': '/g', 'docs': '/d'};
        if (call.method == 'launchGame') {
          arguments = call.arguments as Map<Object?, Object?>;
          return {'success': true};
        }
        return null;
      });
      final outcome = await S2ArmInternalService.launch('/export', pairingFilePath: '/pair');
      S2ArmInternalService.sessionRunningForTesting = false;
      expect(outcome.success, isTrue);
      expect(arguments!['saveFolder'], '${temp.path}/Documents/S2Arm/Saves/Test Game [$gid]');
    });

    test('every locale carries the save strings', () {
      for (final code in Switch2LibraryLocale.values.keys) {
        for (final key in const ['importSave', 'importSaveHint', 'openSaves', 'openSavesHint', 'openSavesFailed', 'saveImported',
            'saveImportedBackup', 'saveGameRunning', 'saveEmpty', 'saveSameFolder', 'saveNotExport', 'saveFailed',
            'saveChooseGame', 'saveNoGame', 'saveImportedForId']) {
          expect(Switch2LibraryLocale.values[code]![key], isNotEmpty, reason: '$code $key');
        }
      }
    });

    group('syncShaderCatalog', () {
      const catGid = '04007EF01F8AE000';
      late Directory catRoot;
      late Duration origPrepareTimeout;
      late Duration origNativeTimeout;
      late Duration origCancelGrace;

      setUp(() async {
        origPrepareTimeout = S2ArmInternalService.catalogPrepareStallTimeout;
        origNativeTimeout = S2ArmInternalService.catalogNativeHeartbeatTimeout;
        origCancelGrace = S2ArmInternalService.catalogCancelGraceTimeout;
        S2ArmPsoCatalogService.resetForTesting();
        catRoot = Directory('${temp.path}/Library/S2Arm/Catalog')..createSync(recursive: true);
        S2ArmPsoCatalogService.catalogRootDirectory = () async => catRoot;
        final tsvBytes = utf8.encode('# test catalog\nC\t0123456789abcdef_b\n');
        final gzBytes = Uint8List.fromList(gzip.encode(tsvBytes));
        final digest = sha256.convert(gzBytes).toString();
        final gameCatDir = Directory('${catRoot.path}/$catGid')..createSync(recursive: true);
        File('${gameCatDir.path}/nxnative_pso.tsv').writeAsBytesSync(tsvBytes);
        File('${gameCatDir.path}/meta.json').writeAsStringSync(jsonEncode({'gid': catGid, 'gzSha256': digest}));
        S2ArmPsoCatalogService.loadIndexAsset = () async => jsonEncode({
              'schema': 1,
              'source': {'repo': 'seedds/nxnative', 'commit': 'test'},
              'baseUrl': 'https://example.invalid/games',
              'upstreamFallbackUrl': '',
              'games': {
                catGid: {
                  'file': '$catGid/pso_manifest.tsv.gz',
                  'gzSha256': digest,
                  'gzBytes': gzBytes.length,
                  'rawBytes': tsvBytes.length,
                  'compatRows': 1,
                  'uniqueStages': 1,
                },
              },
            });
      });

      tearDown(() {
        S2ArmInternalService.catalogPrepareStallTimeout = origPrepareTimeout;
        S2ArmInternalService.catalogNativeHeartbeatTimeout = origNativeTimeout;
        S2ArmInternalService.catalogCancelGraceTimeout = origCancelGrace;
        S2ArmPsoCatalogService.resetForTesting();
      });

      test('negative fraction arrives as indeterminate and skips done/reused flash', () async {
        S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'status') return {'engineLoaded': false, 'melonxCoreLoaded': false};
          if (call.method == 'detectExport') return {'success': true, 'exportDir': '/export', 'gid': catGid};
          if (call.method == 'configureLaunchJournal') return true;
          if (call.method == 'prepareGame') {
            await messenger.handlePlatformMessage(
              channel.name,
              channel.codec.encodeMethodCall(const MethodCall('prepareProgress', {
                'step': 'done',
                'index': 6,
                'count': 6,
                'fraction': 1.0,
                'detail': 'reused',
              })),
              (_) {},
            );
            return {'success': true, 'gid': catGid, 'reused': true};
          }
          if (call.method == 'syncShaderCatalog') {
            await messenger.handlePlatformMessage(
              channel.name,
              channel.codec.encodeMethodCall(const MethodCall('prepareProgress', {
                'step': 'catalog',
                'phase': 'scan',
                'detail': 'Fire Emblem',
                'fraction': -1.0,
                'done': 0,
                'total': 0,
              })),
              (_) {},
            );
            await messenger.handlePlatformMessage(
              channel.name,
              channel.codec.encodeMethodCall(const MethodCall('prepareProgress', {
                'step': 'catalog',
                'phase': 'bake',
                'detail': 'Fire Emblem',
                'fraction': 0.85,
                'done': 50,
                'total': 100,
              })),
              (_) {},
            );
            return {
              'success': true,
              'stagesWanted': 10,
              'stagesAlreadyCurrent': 6,
              'stagesNewlyTranslated': 4,
              'psoRowsMaterialized': 20,
            };
          }
          return null;
        });

        final seen = <S2ArmImportProgress>[];
        final outcome = await S2ArmInternalService.syncShaderCatalog(
          '/export',
          displayName: 'Fire Emblem',
          onProgress: seen.add,
        );
        expect(outcome.success, isTrue);
        expect(seen.any((p) => p.step == 'done'), isFalse);
        expect(seen.any((p) => p.phase == 'scan' && p.fraction == null && p.overall == null), isTrue);
        expect(seen.any((p) => p.phase == 'bake' && p.overall != null && p.overall! >= 0.85), isTrue);
      });

      test('times out cleanly with prepareTimeout if prepareGame stalls with no progress', () async {
        S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
        S2ArmInternalService.catalogPrepareStallTimeout = const Duration(milliseconds: 60);
        final blocker = Completer<Map<String, dynamic>>();
        var cancelCalls = 0;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'status') return {'engineLoaded': false, 'melonxCoreLoaded': false};
          if (call.method == 'detectExport') return {'success': true, 'exportDir': '/export', 'gid': catGid};
          if (call.method == 'configureLaunchJournal') return true;
          if (call.method == 'prepareGame') return blocker.future;
          if (call.method == 'cancelPrepare') {
            cancelCalls++;
            return true;
          }
          return null;
        });

        final outcome = await S2ArmInternalService.syncShaderCatalog('/export', displayName: 'Fire Emblem');
        blocker.complete({'success': false, 'code': 'cancelled'});
        await Future<void>.delayed(Duration.zero);
        expect(outcome.success, isFalse);
        expect(outcome.error, 'prepareTimeout');
        expect(cancelCalls, greaterThanOrEqualTo(1));
      });

      test('times out cleanly with catalogSyncTimeout if native sends no heartbeat', () async {
        S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
        S2ArmInternalService.catalogNativeHeartbeatTimeout = const Duration(milliseconds: 60);
        final blocker = Completer<Map<String, dynamic>>();
        var cancelCalls = 0;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'status') return {'engineLoaded': false, 'melonxCoreLoaded': false};
          if (call.method == 'detectExport') return {'success': true, 'exportDir': '/export', 'gid': catGid};
          if (call.method == 'configureLaunchJournal') return true;
          if (call.method == 'prepareGame') return {'success': true, 'gid': catGid, 'reused': true};
          if (call.method == 'syncShaderCatalog') return blocker.future;
          if (call.method == 'cancelPrepare') {
            cancelCalls++;
            return true;
          }
          return null;
        });

        final outcome = await S2ArmInternalService.syncShaderCatalog('/export', displayName: 'Fire Emblem');
        blocker.complete({'success': false, 'cancelled': true, 'code': 'cancelled'});
        await Future<void>.delayed(Duration.zero);
        expect(outcome.success, isFalse);
        expect(outcome.error, 'catalogSyncTimeout');
        expect(cancelCalls, greaterThanOrEqualTo(1));
      });

      test('control.cancel unwinds cleanly even if native sync ignores cancel', () async {
        S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
        S2ArmInternalService.catalogNativeHeartbeatTimeout = const Duration(seconds: 5);
        S2ArmInternalService.catalogCancelGraceTimeout = const Duration(milliseconds: 50);
        final blocker = Completer<Map<String, dynamic>>();
        final control = S2ArmImportControl();
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'status') return {'engineLoaded': false, 'melonxCoreLoaded': false};
          if (call.method == 'detectExport') return {'success': true, 'exportDir': '/export', 'gid': catGid};
          if (call.method == 'configureLaunchJournal') return true;
          if (call.method == 'prepareGame') return {'success': true, 'gid': catGid, 'reused': true};
          if (call.method == 'syncShaderCatalog') {
            Future<void>.delayed(const Duration(milliseconds: 10), control.cancel);
            return blocker.future;
          }
          if (call.method == 'cancelPrepare') return true;
          return null;
        });

        final outcome = await S2ArmInternalService.syncShaderCatalog(
          '/export',
          displayName: 'Fire Emblem',
          control: control,
        );
        blocker.complete({'success': false, 'cancelled': true, 'code': 'cancelled'});
        await Future<void>.delayed(Duration.zero);
        expect(outcome.success, isFalse);
        expect(outcome.cancelled, isTrue);
        expect(outcome.error, 'cancelled');
      });

      test('launch succeeds with unconfiguredEngine and syncShaderCatalog requires restart once configured', () async {
        S2ArmInternalService.availabilityForTesting = const S2ArmRuntimeAvailability(S2ArmRuntimeState.ready);
        var unconfigured = true;
        messenger.setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'status':
              return {
                'available': true,
                'melonxCoreLoaded': false,
                'engineLoaded': true,
                'unconfiguredEngine': unconfigured,
                'parkedGameId': '',
                'retryGameId': '',
              };
            case 'detectExport':
              return {'success': true, 'exportDir': '/export', 'gid': catGid};
            case 'prepareGame':
              return {'success': true, 'gid': catGid, 'reused': true, 'imagesPath': '/i', 'moduleDir': '/m', 'gameData': '/g', 'docs': '/d'};
            case 'launchGame':
              await messenger.handlePlatformMessage(
                channel.name,
                channel.codec.encodeMethodCall(const MethodCall('sessionEnded', {'code': 0, 'reason': 'quit'})),
                (_) {},
              );
              return {'success': true, 'gid': catGid, 'stage': 'running'};
          }
          return null;
        });

        final launched = await S2ArmInternalService.launch('/export', pairingFilePath: '/pair');
        expect(launched.success, isTrue);

        unconfigured = false;
        final syncOutcome = await S2ArmInternalService.syncShaderCatalog('/export', displayName: 'Fire Emblem');
        expect(syncOutcome.success, isFalse);
        expect(syncOutcome.error, 'engineRestartRequired');
      });
    });
  });
}
