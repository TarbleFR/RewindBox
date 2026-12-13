import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/utils/gamepad_nav.dart';

class _MobileNavigation extends GamepadNavigation {
  _MobileNavigation({required super.onNavigateDown});

  @override
  bool get isDesktop => false;
}

class _IosNavigation extends GamepadNavigation {
  _IosNavigation({
    super.onNavigateDown,
    super.onNavigateRight,
    super.onSelectItem,
    super.onBack,
    super.onFavorite,
    super.onXButton,
    super.onSettings,
  });

  @override
  bool get isIOS => true;

  @override
  bool get isWindows => false;

  @override
  bool get isAndroid => false;

  @override
  bool get isDesktop => false;
}

void main() {
  test(
    'iOS gamepad bridge discovers connected pads and emits canonical keys',
    () {
      final listener = File(
        'packages/gamepads_darwin/ios/Classes/GamepadsListener.swift',
      ).readAsStringSync();
      final plugin = File(
        'packages/gamepads_darwin/ios/Classes/GamepadsIosPlugin.swift',
      ).readAsStringSync();
      final translator = File(
        'lib/utils/gamepad_translator.dart',
      ).readAsStringSync();

      expect(listener, contains('GCController.controllers()'));
      expect(listener, contains('gamepad.valueChangedHandler'));
      expect(listener, contains('firstIndex(of: gamepad)'));

      expect(plugin, isNot(contains('sfSymbolsName')));
      expect(plugin, contains('lastEmittedValues'));
      expect(plugin, contains('analogRestDeadzone'));
      expect(plugin, contains('("dpadup",'));
      expect(plugin, contains('("dpaddown",'));
      expect(plugin, contains('("leftthumbstickx",'));
      expect(plugin, contains('("a", gamepad.buttonA.value)'));

      expect(translator, contains('Platform.isWindows || Platform.isIOS'));
      expect(translator, contains('_translateNamedGamepadKey'));
      expect(translator, contains("case 'dpadup':"));
      expect(translator, contains("case 'leftthumbstickx':"));
      expect(translator, contains("case 'home':"));
    },
  );

  // Regression (27 October 2026): after a game the menu no longer followed the
  // controller until it was reconnected. GameController keeps one
  // valueChangedHandler per pad; RPCS3's input bridge replaced the menu's and
  // set it to nil at teardown, and the listener never reinstalled it for a
  // pad it already knew. The Swift and Objective-C++ halves cannot run on the
  // Linux test host, so their contract is checked here; the Dart side
  // (one reclaim per ended session) runs in test/game_audio_handoff_test.py.
  testWidgets('the menu takes the controller back when a game session ends', (
    tester,
  ) async {
    final listener = File(
      'packages/gamepads_darwin/ios/Classes/GamepadsListener.swift',
    ).readAsStringSync();
    final plugin = File(
      'packages/gamepads_darwin/ios/Classes/GamepadsIosPlugin.swift',
    ).readAsStringSync();
    final channel = File(
      'packages/gamepads_platform_interface/lib/'
      'method_channel_gamepads_platform_interface.dart',
    ).readAsStringSync();
    final manager = File(
      'lib/services/game_launch_manager.dart',
    ).readAsStringSync();
    final rpcs3 = File(
      'packages/rpcs3_internal_bridge/ios/Classes/RPCS3GameInputController.mm',
    ).readAsStringSync();

    final reclaim = listener.substring(
      listener.indexOf('func reclaimHandlers()'),
      listener.indexOf('@objc private func joystickDidConnect'),
    );
    expect(reclaim, contains('installHandler(on: gamepad)'));
    expect(reclaim, contains('handlerQueue = .main'));
    expect(plugin, contains('case "reclaimGamepads":'));
    expect(plugin, contains('gamepads.reclaimHandlers()'));
    expect(channel, contains("'reclaimGamepads'"));
    expect(manager, contains('Gamepads.reclaim()'));

    final unbind = rpcs3.substring(
      rpcs3.indexOf('- (void)unbindPhysicalController {'),
    );
    final unbindBody = unbind.substring(0, unbind.indexOf('\n}\n'));
    expect(unbindBody, isNot(contains('valueChangedHandler = nil')));
    expect(unbindBody, contains('= self.previousExtendedHandler;'));
    expect(
      rpcs3,
      contains('self.previousExtendedHandler = pad.valueChangedHandler;'),
    );

    // A modal can close before controller discovery answers. Disposal must
    // release keyboard input on iOS too, and stale initialization must never
    // register a listener after the next layer has taken ownership.
    const nativeChannel = MethodChannel('xyz.luan/gamepads');
    final messenger = tester.binding.defaultBinaryMessenger;
    final pending = <Completer<List<Object>>>[];
    messenger.setMockMethodCallHandler(nativeChannel, (_) {
      final result = Completer<List<Object>>();
      pending.add(result);
      return result.future;
    });
    final sfxWasEnabled = SfxService().isEnabled;
    SfxService().setEnabled(false);
    var steps = 0;
    final nav = _MobileNavigation(onNavigateDown: () => steps++);
    Future<void> pressDown() async {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 180)),
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
    }

    Future<void> nativeEventAfterDispose(String id) async {
      // Any leaked event subscription would query this newly seen device.
      await messenger.handlePlatformMessage(
        nativeChannel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('onGamepadEvent', {
            'gamepadId': id,
            'time': DateTime.now().millisecondsSinceEpoch,
            'type': 'button',
            'key': '0',
            'value': 1.0,
          }),
        ),
        null,
      );
      await tester.pump();
    }

    try {
      nav.initialize();
      await tester.pump();
      expect(pending, hasLength(1));
      nav.activate();
      nav.dispose();
      expect(nav.isActive, isFalse);
      pending[0].complete([]);
      await tester.pump();
      nav.activate();
      await pressDown();
      expect(steps, 0);
      await nativeEventAfterDispose('closed-before-discovery');
      expect(pending, hasLength(1));

      // Reinitialization is supported; an older concurrent call completing
      // last must neither duplicate nor replace the current subscription.
      nav.initialize();
      nav.initialize();
      await tester.pump();
      expect(pending, hasLength(3));
      pending[2].complete([]);
      await tester.pump();
      pending[1].complete([]);
      await tester.pump();
      nav.activate();
      await pressDown();
      expect(steps, 1);

      nav.dispose();
      await tester.pump();
      expect(nav.isActive, isFalse);
      // Reactivation alone cannot resurrect removed keyboard/native handlers.
      nav.activate();
      await pressDown();
      expect(steps, 1);
      await nativeEventAfterDispose('closed-after-reinitialization');
      expect(pending, hasLength(3));
    } finally {
      nav.dispose();
      for (final result in pending) {
        if (!result.isCompleted) result.complete([]);
      }
      messenger.setMockMethodCallHandler(nativeChannel, null);
      SfxService().setEnabled(sfxWasEnabled);
    }
  });

  testWidgets(
    'iOS fires face buttons on press, accepts rapid d-pad taps < 128 ms, and applies normalized stick hysteresis',
    (tester) async {
      const nativeChannel = MethodChannel('xyz.luan/gamepads');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(nativeChannel, (_) async => <Object>[]);
      final sfxWasEnabled = SfxService().isEnabled;
      SfxService().setEnabled(false);

      final calls = <String>[];
      final nav = _IosNavigation(
        onNavigateDown: () => calls.add('down'),
        onNavigateRight: () => calls.add('right'),
        onSelectItem: () => calls.add('a'),
        onBack: () => calls.add('b'),
        onXButton: () => calls.add('x'),
        onFavorite: () => calls.add('y'),
        onSettings: () => calls.add('menu'),
      );

      Future<void> emit(String key, double value, {String type = 'button'}) async {
        await tester.runAsync(() async {
          await messenger.handlePlatformMessage(
            nativeChannel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('onGamepadEvent', <String, Object>{
                'gamepadId': 'ios-pad-1',
                'time': 0,
                'type': type,
                'key': key,
                'value': value,
              }),
            ),
            null,
          );
          await Future<void>.delayed(const Duration(milliseconds: 10));
        });
      }

      Future<void> waitMs(int ms) =>
          tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));

      try {
        await tester.runAsync(() async {
          nav.initialize();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        nav.activate();
        await waitMs(200);

        // 1. Face/system buttons must dispatch immediately on PRESS (1.0), not release.
        for (final key in ['a', 'b', 'x', 'y', 'menu']) {
          await emit(key, 1.0);
          expect(calls, contains(key), reason: '$key should fire on press');
          await emit(key, 0.0);
          await waitMs(135);
        }
        expect(calls, ['a', 'b', 'x', 'y', 'menu']);
        calls.clear();

        // 2. Rapid distinct D-pad taps (< 128 ms apart) must never be swallowed.
        await emit('dpaddown', 1.0);
        await emit('dpaddown', 0.0);
        await waitMs(25);
        await emit('dpaddown', 1.0);
        await emit('dpaddown', 0.0);
        await waitMs(25);
        await emit('dpadright', 1.0);
        await emit('dpadright', 0.0);
        expect(calls, ['down', 'down', 'right']);
        calls.clear();

        // 3. Left stick uses normalized [-1, 1] engage (0.60) and release (< 0.50),
        // without double-firing on analog micro-jitter while held.
        await emit('leftthumbsticky', -0.65, type: 'analog');
        expect(calls, ['down']);
        await emit('leftthumbsticky', -0.72, type: 'analog');
        await emit('leftthumbsticky', -0.88, type: 'analog');
        expect(calls, ['down']);
        await emit('leftthumbsticky', -0.30, type: 'analog');
        await waitMs(25);
        await emit('leftthumbsticky', -0.65, type: 'analog');
        expect(calls, ['down', 'down']);
      } finally {
        nav.dispose();
        messenger.setMockMethodCallHandler(nativeChannel, null);
        SfxService().setEnabled(sfxWasEnabled);
      }
    },
  );
}
