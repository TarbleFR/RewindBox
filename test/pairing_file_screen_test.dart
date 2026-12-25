import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/l10n/pairing_file_locale.dart';
import 'package:neostation/screens/settings_screen/pairing_file_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('neostation/stikjit');
const _events = EventChannel('neostation/stikjit/pairing_events');
const _paths = MethodChannel('plugins.flutter.io/path_provider');
const _gamepads = MethodChannel('xyz.luan/gamepads');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory tempDir;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [
        MapLocale('en', AppLocale.en),
        MapLocale('fr', AppLocale.fr),
      ],
      initLanguageCode: 'en',
    );
  });

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('pairing_screen_test_');
    messenger.setMockMethodCallHandler(_gamepads, (_) async => <dynamic>[]);
    messenger.setMockMethodCallHandler(_paths, (_) async => tempDir.path);
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_gamepads, null);
    messenger.setMockMethodCallHandler(_channel, null);
    messenger.setMockMethodCallHandler(_paths, null);
    messenger.setMockStreamHandler(_events, null);
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Future<void> settleLoading(WidgetTester tester) async {
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
      if (find.byType(CircularProgressIndicator).evaluate().isEmpty) break;
    }
  }

  Future<void> pumpRealAsync(WidgetTester tester, {int ticks = 10}) async {
    for (var i = 0; i < ticks; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
  }

  Future<void> pumpScreen(
    WidgetTester tester, {
    Locale locale = const Locale('fr'),
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: locale,
        localizationsDelegates:
            FlutterLocalization.instance.localizationsDelegates,
        supportedLocales: const <Locale>[Locale('en'), Locale('fr')],
        home: const PairingFileScreen(),
      ),
    );
    await settleLoading(tester);
  }

  Future<void> unmountScreen(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }

  testWidgets('iOS 27+: shows on-device pairing, live PIN, no export controls', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    MockStreamHandlerEventSink? eventSink;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      switch (call.method) {
        case 'getOnDevicePairingCapabilities':
          return <String, Object>{
            'supported': true,
            'iosMajorVersion': 27,
            'iosVersion': '27.1.0',
            'ffiBundled': true,
            'active': false,
          };
        case 'startOnDevicePairing':
          return <String, Object>{'started': true};
        case 'cancelOnDevicePairing':
          return <String, Object>{'cancelled': true};
        default:
          return null;
      }
    });
    messenger.setMockStreamHandler(
      _events,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          eventSink = sink;
        },
        onCancel: (_) {
          eventSink = null;
        },
      ),
    );

    await pumpScreen(tester);

    expect(find.text('Créer sur cet iPhone'), findsWidgets);
    expect(find.textContaining('export', findRichText: true), findsOneWidget);
    expect(find.byIcon(Icons.share), findsNothing);
    expect(find.byIcon(Icons.ios_share), findsNothing);

    await tester.tap(find.widgetWithText(FilledButton, 'Créer sur cet iPhone'));
    await tester.pump();
    eventSink?.success(<String, Object>{'phase': 'pinReady', 'pin': '482913'});
    await tester.pump();

    expect(find.text('482913'), findsOneWidget);
    expect(find.text('Ouvrir Réglages'), findsNothing);
    expect(find.text('Annuler'), findsOneWidget);

    eventSink?.success(<String, Object>{'phase': 'completed', 'installed': true});
    await pumpRealAsync(tester);

    expect(find.text('Installé et valide pour RewindBox'), findsOneWidget);

    await unmountScreen(tester);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('iOS 26: falls back to manual import with iOS 27 note', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'getOnDevicePairingCapabilities') {
        return <String, Object>{
          'supported': false,
          'iosMajorVersion': 26,
          'iosVersion': '26.2.0',
          'ffiBundled': true,
          'active': false,
        };
      }
      return null;
    });
    messenger.setMockStreamHandler(
      _events,
      MockStreamHandler.inline(onListen: (_, _) {}, onCancel: (_) {}),
    );

    await pumpScreen(tester, locale: const Locale('en'));

    expect(
      find.textContaining('requires iOS 27 or later'),
      findsOneWidget,
    );
    expect(
      find.widgetWithText(OutlinedButton, 'Import .mobiledevicepairing'),
      findsOneWidget,
    );
    expect(find.text('Create on this iPhone'), findsNothing);
    expect(PairingFileLocale.title, 'title');

    await unmountScreen(tester);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('cancelling active pairing via button and dispose invokes cancel', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    var cancelCalls = 0;
    MockStreamHandlerEventSink? eventSink;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      switch (call.method) {
        case 'getOnDevicePairingCapabilities':
          return <String, Object>{
            'supported': true,
            'iosMajorVersion': 27,
            'iosVersion': '27.1.0',
            'ffiBundled': true,
            'active': false,
          };
        case 'startOnDevicePairing':
          return <String, Object>{'started': true};
        case 'cancelOnDevicePairing':
          cancelCalls++;
          return <String, Object>{'cancelled': true};
        default:
          return null;
      }
    });
    messenger.setMockStreamHandler(
      _events,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          eventSink = sink;
        },
        onCancel: (_) {
          eventSink = null;
        },
      ),
    );

    await pumpScreen(tester);

    // Cancel via explicit Annuler button.
    await tester.tap(find.widgetWithText(FilledButton, 'Créer sur cet iPhone'));
    await tester.pump();
    eventSink?.success(<String, Object>{'phase': 'waitingForSettings'});
    await tester.pump();

    expect(find.textContaining('1. Ouvrez l’app Réglages'), findsOneWidget);
    expect(
      find.textContaining('3. Touchez Jumeler avec RewindBox'),
      findsOneWidget,
    );
    expect(find.text('Ouvrir Réglages'), findsNothing);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Annuler'));
    await pumpRealAsync(tester);
    expect(cancelCalls, 1);
    expect(find.text('Jumelage annulé.'), findsOneWidget);

    // Cancel via screen disposal while pairing is still active.
    await tester.tap(find.widgetWithText(FilledButton, 'Créer sur cet iPhone'));
    await tester.pump();
    eventSink?.success(<String, Object>{'phase': 'waitingForSettings'});
    await tester.pump();

    await unmountScreen(tester);
    await tester.pump();
    expect(cancelCalls, 2);
    debugDefaultTargetPlatformOverride = null;
  });
}
