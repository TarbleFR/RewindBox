#!/usr/bin/env python3
"""Run the actual GameLaunchManager with controllable audio/native dependencies.

Only platform and I/O services are doubled. The production manager and its
asynchronous finalization order are compiled unchanged with Flutter's notifier.
"""
from pathlib import Path
import os
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
manager = (ROOT / 'lib/services/game_launch_manager.dart').read_text()
manager = re.sub(r'^import .*;\n', '', manager, flags=re.M)
fixture = r'''
import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
class Platform {
  static bool get isIOS => true;
  static bool get isAndroid => false;
  static String get operatingSystem => 'ios';
}
final events = <String>[];
class LoggerService {
  static final instance = LoggerService();
  void i(String s) {}
  void w(String s) {}
  void d(String s) {}
  void e(String s, {Object? error, StackTrace? stackTrace}) {}
}
class GameService {
  static void clearOnGameReturnedCallback() {}
  static void clearOnProcessExitCallback() {}
  static void setOnGameReturnedCallback(void Function(Object?) cb) {}
  static void setOnProcessExitCallback(void Function() cb) {}
  static bool running = true;
  static Future<bool> isEmulatorRunning(String? exe) async => running;
}
class MelonxInternalService {
  static bool quarantined = false;
  static final controller = StreamController<Map<String, dynamic>>.broadcast();
  static Stream<Map<String, dynamic>> get sessionEvents => controller.stream;
  static Future<bool> refreshSessionQuarantine() async => quarantined;
}
class LibretroInternalBridge {
  static final controller = StreamController<Map<String, dynamic>>.broadcast();
  static Stream<Map<String, dynamic>> get sessionEvents => controller.stream;
}
class Armsx2InternalBridge {
  static final controller = StreamController<Map<String, dynamic>>.broadcast();
  static Stream<Map<String, dynamic>> get sessionEvents => controller.stream;
}
class XeniaInternalBridge {
  static Stream<Map<String, dynamic>> get sessionEvents => const Stream.empty();
}
class S2ArmInternalService {
  static const sessionExecutable = 'ios_s2arm_internal';
  static bool get sessionRunning => false;
  static Stream<({int code, String reason})> get sessionEvents => const Stream.empty();
}
class SfxService {
  static final instance = SfxService._();
  factory SfxService() => instance;
  SfxService._();
  bool isEnabled = true;
  void setEnabled(bool value) { isEnabled = value; events.add('sfx:$value'); }
}
class MusicPlayerService {
  static final instance = MusicPlayerService._();
  factory MusicPlayerService() => instance;
  MusicPlayerService._();
  bool playing = true, wasPlaying = false, failResume = false;
  Future<void> pauseForGame() async {
    events.add('pause'); wasPlaying = playing; playing = false;
  }
  Future<void> resumeAfterGame() async {
    expect(AudioPolicyService().active, isTrue);
    events.add('resume');
    if (failResume) throw StateError('injected audio backend error');
    playing = wasPlaying; wasPlaying = false;
  }
}
class AudioPolicyService {
  static final instance = AudioPolicyService._();
  factory AudioPolicyService() => instance;
  AudioPolicyService._();
  Completer<void>? activation;
  bool active = false;
  Future<void> restoreAfterGameSession() async {
    events.add('activate'); await activation?.future;
    active = true; events.add('activated');
  }
}
class Gamepads {
  // The iOS bridge gives the menu its controller back once the engine ended.
  static Future<void> reclaim() async { events.add('reclaim'); }
}
Future<void> flush() async {
  for (var i = 0; i < 20; ++i) { await Future<void>.value(); }
}
'''
scenarios = r'''
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final manager = GameLaunchManager();
  final audio = AudioPolicyService();
  final music = MusicPlayerService();
  final sfx = SfxService();
  // HomeMusicService (Build 448) restarts the ambient music when the
  // manager notifies that its session is over: that notification must come
  // after the audio session is restored and the menu voices resumed.
  manager.addListener(() { if (!manager.isActive) events.add('inactive'); });
  setUp(() { events.clear(); audio.active = false; audio.activation = null; music.failResume = false; });
  test('100 returns reactivate before voices and preserve muted preferences', () async {
    for (var i = 0; i < 100; ++i) {
      events.clear(); audio.active = false; audio.activation = Completer<void>();
      final effects = i.isEven, playing = i % 3 == 0;
      sfx.isEnabled = effects; music.playing = playing;
      await manager.beginSession();
      // An embedded engine that reports its own end (ARMSX2; Dusklight was
      // the vehicle until its removal, docs/ports-removal-2026-10-20.md).
      manager.onGameStarted(emulatorExe: 'ios_armsx2_internal');
      Armsx2InternalBridge.controller.add({'reason': 'native-return'});
      await flush(); expect(manager.phase, GameLaunchPhase.closing);
      manager.completeClose(); manager.onDialogDisposed(); manager.onDialogDisposed();
      await flush();
      expect(events.where((e) => e == 'activate').length, 1);
      // Controller input returns to the menu once per ended session, without
      // waiting for the audio handoff.
      expect(events.where((e) => e == 'reclaim').length, 1);
      expect(music.playing, isFalse); expect(sfx.isEnabled, isFalse);
      expect(events, isNot(contains('inactive')));
      audio.activation!.complete(); await flush();
      expect(events.indexOf('activated'), lessThan(events.indexOf('resume')));
      expect(events.indexOf('resume'), lessThan(events.indexOf('inactive')));
      expect(events.where((e) => e == 'inactive').length, 1);
      expect(manager.isActive, isFalse);
      expect(music.playing, playing); expect(sfx.isEnabled, effects);
    }
  });
  test('rapid new launch waits for the old activation instead of being interrupted', () async {
    sfx.isEnabled = true; music.playing = true;
    await manager.beginSession(); manager.completeClose();
    audio.activation = Completer<void>(); manager.onDialogDisposed(); await flush();
    var newLaunchReady = false;
    final next = manager.beginSession().then((_) { newLaunchReady = true; });
    await flush(); expect(newLaunchReady, isFalse);
    audio.activation!.complete(); await next;
    expect(events.last, 'pause'); expect(music.playing, isFalse);
    expect(sfx.isEnabled, isFalse); expect(manager.phase, GameLaunchPhase.launching);
    audio.activation = null;
    manager.completeClose(); manager.onDialogDisposed(); await flush();
    expect(music.playing, isTrue); expect(sfx.isEnabled, isTrue);
  });
  test('failed launch and a playback failure still release the completion barrier', () async {
    sfx.isEnabled = false; music.playing = false;
    await manager.beginSession(); music.failResume = true;
    manager.onDialogDisposed(); await flush();
    expect(manager.isActive, isFalse); expect(sfx.isEnabled, isFalse);
    music.failResume = false;
    await manager.beginSession();
    manager.onDialogDisposed(); await flush();
    expect(manager.isActive, isFalse);
  });
  test('rejected initialization restores frontend audio exactly once', () async {
    sfx.isEnabled = true; music.playing = true;
    await manager.beginSession();
    manager.markInitializationFailed(nativeStillActive: false);
    manager.onDialogDisposed(); manager.onDialogDisposed(); await flush();
    expect(manager.isActive, isFalse); expect(music.playing, isTrue);
    expect(events.where((s) => s == 'activate').length, 1);
    expect(events.where((s) => s == 'resume').length, 1);
  });
  test('quarantined native initialization retains audio ownership', () async {
    sfx.isEnabled = true; music.playing = true;
    await manager.beginSession();
    manager.markInitializationFailed(nativeStillActive: true);
    manager.onDialogDisposed(); await flush();
    expect(events, isNot(contains('activate'))); expect(events, isNot(contains('resume')));
    expect(music.playing, isFalse); expect(sfx.isEnabled, isFalse);
  });
  test('Libretro and MeloNX close immediately on native sessionEnded without waiting for polling', () async {
    sfx.isEnabled = true; music.playing = true;
    MelonxInternalService.quarantined = false;
    await manager.beginSession();
    manager.onGameStarted(emulatorExe: 'ios_libretro_internal');
    LibretroInternalBridge.controller.add({'reason': 'user_exit', 'success': true});
    await flush();
    expect(manager.phase, GameLaunchPhase.closing);
    manager.completeClose(); manager.onDialogDisposed(); await flush();
    expect(manager.isActive, isFalse);
    expect(music.playing, isTrue); expect(sfx.isEnabled, isTrue);

    await manager.beginSession();
    manager.onGameStarted(emulatorExe: 'ios_melonx_internal');
    MelonxInternalService.controller.add({'reason': 'closed', 'quarantined': false});
    await flush();
    expect(manager.phase, GameLaunchPhase.closing);
    expect(manager.closeFailureKey, isNull);
    manager.completeClose(); manager.onDialogDisposed(); await flush();
    expect(manager.isActive, isFalse);
    expect(music.playing, isTrue); expect(sfx.isEnabled, isTrue);

    MelonxInternalService.quarantined = true;
    await manager.beginSession();
    manager.onGameStarted(emulatorExe: 'ios_melonx_internal');
    MelonxInternalService.controller.add({'reason': 'quarantined', 'quarantined': true});
    await flush();
    expect(manager.phase, GameLaunchPhase.closing);
    expect(manager.closeFailureKey, 'quarantined');
    manager.completeClose(); manager.userDismiss(); manager.onDialogDisposed(); await flush();
    expect(manager.isActive, isFalse);
    expect(music.playing, isFalse); expect(sfx.isEnabled, isFalse);
    MelonxInternalService.quarantined = false;
  });
}
'''
with tempfile.TemporaryDirectory(prefix='neostation-audio-handoff-') as directory:
    root = Path(directory)
    (root / 'test').mkdir()
    (root / 'pubspec.yaml').write_text('''name: neostation_audio_handoff_harness
environment:
  sdk: '>=3.9.2 <4.0.0'
dependencies:
  flutter:
    sdk: flutter
dev_dependencies:
  flutter_test:
    sdk: flutter
''')
    (root / 'test/audio_test.dart').write_text(fixture + manager + scenarios)
    subprocess.run([os.environ.get('FLUTTER_BIN', 'flutter'), 'test', '--reporter', 'expanded'], cwd=root, check=True)
