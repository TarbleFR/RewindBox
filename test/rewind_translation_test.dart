import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/diagnostics_directory.dart';
import 'package:rewind_translation/rewind_translation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('RewindTranslationSettings', () {
    test('defaults to disabled, auto source, French target, overlay mode', () {
      const settings = RewindTranslationSettings();
      expect(settings.enabled, isFalse);
      expect(settings.sourceLanguage, 'auto');
      expect(settings.targetLanguage, 'fr');
      expect(settings.continuousMode, isTrue);
      expect(settings.displayStyle, RewindTranslationDisplayStyle.overlay);
      expect(settings.backdropOpacity, closeTo(0.78, 0.001));
      expect(settings.textScale, closeTo(1.0, 0.001));
    });

    test('round-trips map serialization and clamps opacity/textScale', () {
      final parsed = RewindTranslationSettings.fromMap(<Object?, Object?>{
        'enabled': true,
        'sourceLanguage': 'ja',
        'targetLanguage': 'fr',
        'continuousMode': false,
        'displayStyle': 'subtitles',
        'backdropOpacity': 5.0,
        'textScale': 0.2,
        'showQuickTranslateButton': false,
        'isPerGameOverride': true,
      });
      expect(parsed.enabled, isTrue);
      expect(parsed.sourceLanguage, 'ja');
      expect(parsed.targetLanguage, 'fr');
      expect(parsed.continuousMode, isFalse);
      expect(parsed.displayStyle, RewindTranslationDisplayStyle.subtitles);
      expect(parsed.backdropOpacity, 1.0);
      expect(parsed.textScale, 0.75);
      expect(parsed.showQuickTranslateButton, isFalse);
      expect(parsed.isPerGameOverride, isTrue);

      final wire = parsed.toMap();
      expect(wire['displayStyle'], 'subtitles');
      expect(wire['sourceLanguage'], 'ja');
      expect(wire['targetLanguage'], 'fr');
    });
  });

  group('RewindTranslationClient', () {
    const channel = MethodChannel('rewindbox/rewind_translation_test');
    final recordedCalls = <MethodCall>[];

    setUp(() {
      recordedCalls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        recordedCalls.add(call);
        switch (call.method) {
          case 'getSettings':
            return <String, Object?>{
              'enabled': true,
              'sourceLanguage': 'ja',
              'targetLanguage': 'fr',
              'continuousMode': true,
              'displayStyle': 'overlay',
              'backdropOpacity': 0.80,
              'textScale': 1.10,
              'showQuickTranslateButton': true,
              'isPerGameOverride': true,
            };
          case 'saveSettings':
          case 'resetGameSettings':
          case 'prepareLanguageModel':
            return true;
          case 'checkLanguageAvailability':
            return 'installed';
          case 'supportedLanguages':
            return <String>['fr', 'en', 'ja', 'zh-Hans', 'ko'];
          case 'relieveAndSnapshotHostMemory':
            return <String, Object?>{
              'footprintBytes': 512 * 1024 * 1024,
              'residentBytes': 320 * 1024 * 1024,
              'compressedBytes': 64 * 1024 * 1024,
              'availableBytes': 4096 * 1024 * 1024,
              'physicalMemoryBytes': 8192 * 1024 * 1024,
              'mallocReliefBytes': 16 * 1024 * 1024,
            };
          default:
            return null;
        }
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('forwards settings, model availability, prepare, locale, and cache clear', () async {
      final client = RewindTranslationClient(channel: channel, supported: true);

      await client.setAppLocale('fr');
      final loaded = await client.getSettings(gameId: 'SLPM-65001');
      expect(loaded.enabled, isTrue);
      expect(loaded.sourceLanguage, 'ja');
      expect(loaded.isPerGameOverride, isTrue);

      final saved = await client.saveSettings(
        loaded.copyWith(displayStyle: RewindTranslationDisplayStyle.subtitles),
        gameId: 'SLPM-65001',
      );
      expect(saved, isTrue);

      final status = await client.checkLanguageAvailability(
        sourceLanguage: 'ja',
        targetLanguage: 'fr',
      );
      expect(status, RewindTranslationModelStatus.installed);

      final prepared = await client.prepareLanguageModel(
        sourceLanguage: 'ja',
        targetLanguage: 'fr',
      );
      expect(prepared, isTrue);

      final langs = await client.supportedLanguages();
      expect(langs, containsAll(<String>['fr', 'ja', 'en']));

      await client.clearCache();
      await client.resetGameSettings('SLPM-65001');
      final mem = await client.relieveAndSnapshotHostMemory(relieve: true);
      expect(mem, isNotNull);
      expect(mem!.footprintMiB, closeTo(512.0, 0.01));
      expect(mem.compressedMiB, closeTo(64.0, 0.01));
      expect(mem.availableMiB, closeTo(4096.0, 0.01));
      expect(mem.physicalMemoryMiB, closeTo(8192.0, 0.01));
      expect(mem.mallocReliefBytes, 16 * 1024 * 1024);

      final unsupported = RewindTranslationClient(channel: channel, supported: false);
      expect(await unsupported.relieveAndSnapshotHostMemory(), isNull);

      expect(
        recordedCalls.map((c) => c.method).toList(),
        <String>[
          'setAppLocale',
          'getSettings',
          'saveSettings',
          'checkLanguageAvailability',
          'prepareLanguageModel',
          'supportedLanguages',
          'clearCache',
          'resetGameSettings',
          'relieveAndSnapshotHostMemory',
        ],
      );
    });
  });

  test('DiagnosticsDirectory routes rewind_translation logs to System/Translation', () {
    expect(
      DiagnosticsDirectory.categoryForFile('rewind_translation_live.log'),
      'System/Translation',
    );
  });
}
