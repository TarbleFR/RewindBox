import 'dart:async';
import 'dart:io';
import 'package:armsx2_internal_bridge/armsx2_internal_bridge.dart';
import 'package:azahar_metal_internal_bridge/azahar_metal_internal_bridge.dart';
import 'package:beetle_metal_internal_bridge/beetle_metal_internal_bridge.dart';
import 'package:desmume_metal_internal_bridge/desmume_metal_internal_bridge.dart';
import 'package:hinoki_internal_bridge/hinoki_internal_bridge.dart';
import 'package:mupen_metal_internal_bridge/mupen_metal_internal_bridge.dart';
import 'package:libretro_internal_bridge/libretro_internal_bridge.dart';
import 'package:xenia_internal_bridge/xenia_internal_bridge.dart';
import 'package:neostation/services/s2arm_internal_service.dart';
import 'package:flutter/widgets.dart';
import 'package:gamepads/gamepads.dart';
import 'package:neostation/services/logger_service.dart';
import 'audio_policy_service.dart';
import 'game_service.dart';
import 'melonx_internal_service.dart';
import 'music_player_service.dart';
import 'rewindbox_center_service.dart';
import 'sfx_service.dart';

/// Defines the operational phases of a game execution session.
enum GameLaunchPhase {
  /// Preparing to launch the emulator (pausing music, etc.).
  launching,

  /// The game is currently running.
  playing,

  /// The game process has exited and final cleanup is running.
  closing,

  /// The session has fully terminated.
  closed,
}

/// Controller responsible for managing the lifecycle of a game session and its associated UI state.
///
/// Acts as the single source of truth for platform process monitoring, audio management
/// (music and SFX), and state transitions between launching, playing, and closing.
/// Implements [WidgetsBindingObserver] to track app lifecycle changes on Android.
class GameLaunchManager extends ChangeNotifier with WidgetsBindingObserver {
  static final GameLaunchManager _instance = GameLaunchManager._internal();
  factory GameLaunchManager() => _instance;
  GameLaunchManager._internal();

  static final _log = LoggerService.instance;

  /// Current operational phase. Null if no session is active.
  GameLaunchPhase? _phase;

  /// Whether the session dialog can be dismissed by the user.
  ///
  /// On Android, this is only allowed after the user physically returns from the emulator.
  bool _canDismiss = false;

  /// Whether the session termination flow has been initiated.
  bool _isClosing = false;

  /// Stores the user's SFX preference before starting the session.
  bool _sfxWasEnabled = true;
  bool _initializationFailed = false;
  bool _preserveNativeAudio = false;

  /// Localization key explaining a native end that the user must read before
  /// the closed route is removed (MeloNX quarantine: RewindBox must restart).
  String? _closeFailureKey;
  String? get closeFailureKey => _closeFailureKey;

  // A rapid new launch must wait until the previous audio handoff finishes;
  // otherwise its delayed activation can interrupt the new native core.
  Future<void>? _finalization;

  /// Periodic timer for monitoring the emulator process on desktop platforms.
  Timer? _monitoringTimer;

  /// Embedded iOS runtimes live inside NeoStation's process. They must report
  /// their own teardown rather than being mistaken for a missing external
  /// executable by the desktop process poller.
  StreamSubscription<Map<String, dynamic>>? _embeddedSessionSubscription;

  static const Set<String> _embeddedIOSSessionExecutables = <String>{
    'ios_melonx_internal',
    'ios_armsx2_internal',
    'ios_dolphin_internal',
    'ios_rpcs3_internal',
    'ios_xenia_internal',
    'ios_s2arm_internal',
    'ios_libretro_internal',
    'ios_azahar_metal_internal',
    'ios_beetle_metal_internal',
    'ios_desmume_metal_internal',
    'ios_mupen_metal_internal',
  };
  String? _activeEmulatorExe;
  int _sessionGeneration = 0;

  bool _isCurrentPlaying(int generation, String? emulatorExe) =>
      generation == _sessionGeneration &&
      emulatorExe == _activeEmulatorExe &&
      _phase == GameLaunchPhase.playing &&
      !_isClosing;

  bool get _isEmbeddedIOSSession =>
      Platform.isIOS &&
      _embeddedIOSSessionExecutables.contains(_activeEmulatorExe);

  /// The native end event arrives after the embedded runtime has released its
  /// window and resources. Its launch route can close on the next Dart turn.
  bool get closeRouteImmediately => _isEmbeddedIOSSession;

  /// Flag for Android to detect if the app was resumed before monitoring started
  /// (indicating an immediate emulator failure).
  bool _resumedBeforeMonitoring = false;

  GameLaunchPhase? get phase => _phase;
  bool get isActive => _phase != null;

  /// Whether the session management dialog can be manually closed.
  bool get canDismiss {
    if (_phase == GameLaunchPhase.closed && _closeFailureKey != null) {
      return true;
    }
    if (_phase != GameLaunchPhase.playing) return false;
    // In-process iOS runtimes keep receiving controller input while Flutter
    // remains alive behind their native window. Never let A/B/Enter leak into
    // the launch dialog and close the frontend session underneath gameplay.
    // Their explicit native "Return to RewindBox" event owns teardown.
    if (_isEmbeddedIOSSession) return false;
    if (Platform.isAndroid) return _canDismiss;
    return true;
  }

  /// Initiates a new game session lifecycle.
  ///
  /// Pauses background music, disables UI SFX, and registers lifecycle observers.
  Future<void> beginSession() async {
    await _finalization;
    _finalization = null;
    ++_sessionGeneration;
    _monitoringTimer?.cancel();
    _monitoringTimer = null;
    _phase = GameLaunchPhase.launching;
    _canDismiss = false;
    _isClosing = false;
    _initializationFailed = false;
    _preserveNativeAudio = false;
    _closeFailureKey = null;
    _activeEmulatorExe = null;
    unawaited(_embeddedSessionSubscription?.cancel());
    _embeddedSessionSubscription = null;
    WidgetsBinding.instance.addObserver(this);
    _sfxWasEnabled = SfxService().isEnabled;
    SfxService().setEnabled(false);
    await MusicPlayerService().pauseForGame();
    notifyListeners();
    _log.i('[GameLaunchManager] Session started — SFX disabled, music paused.');
  }

  /// Transitions the session to the playing phase and starts platform monitoring.
  ///
  /// Should be called after the emulator process has been successfully created.
  void onGameStarted({String? emulatorExe}) {
    if (_phase == null || _isClosing) return;

    if (Platform.isAndroid && _resumedBeforeMonitoring) {
      _log.w(
        '[GameLaunchManager] Android: resumed during launch phase — emulator likely failed. Triggering close.',
      );
      _triggerClose();
      return;
    }

    _activeEmulatorExe = emulatorExe;
    _phase = GameLaunchPhase.playing;
    notifyListeners();
    _startPlatformMonitoring(emulatorExe);
    _log.i('[GameLaunchManager] Game started — monitoring active.');
  }

  /// Handles an explicit user request to dismiss the session dialog.
  void userDismiss() {
    if (_phase == GameLaunchPhase.closed && _closeFailureKey != null) {
      _log.i('[GameLaunchManager] Native session failure acknowledged.');
      _closeFailureKey = null;
      notifyListeners();
      return;
    }
    if (!canDismiss) {
      _log.d(
        '[GameLaunchManager] userDismiss ignored — canDismiss=$_canDismiss phase=$_phase',
      );
      return;
    }
    _log.i('[GameLaunchManager] User dismissed dialog.');
    _triggerClose();
  }

  /// Internal trigger to begin the termination flow.
  void _triggerClose() {
    if (_isClosing || _phase == null || _phase == GameLaunchPhase.closed) return;
    _isClosing = true;
    _monitoringTimer?.cancel();
    _monitoringTimer = null;
    _phase = GameLaunchPhase.closing;
    notifyListeners();
    _log.i(
      '[GameLaunchManager] Close triggered — entering closing phase at '
      '${DateTime.now().toUtc().toIso8601String()}.',
    );
  }

  /// Marks the post-game cleanup as finished.
  void completeClose() {
    _phase = GameLaunchPhase.closed;
    notifyListeners();
    _log.i(
      '[GameLaunchManager] Close complete at '
      '${DateTime.now().toUtc().toIso8601String()}.',
    );
  }

  /// Cleanup hook for when the session dialog is disposed.
  /// A rejected Switch initialization is not a started game or a forced stop.
  void markInitializationFailed({required bool nativeStillActive}) {
    if (_phase != GameLaunchPhase.launching) return;
    _initializationFailed = true;
    _preserveNativeAudio = nativeStillActive;
  }

  void onDialogDisposed() {
    if (!isActive || _finalization != null) return;
    if (_phase != GameLaunchPhase.closed && !_initializationFailed) {
      _log.w(
        '[GameLaunchManager] Dialog disposed before session ended — forcing cleanup.',
      );
    }
    unawaited(_finalization = _finalize());
  }

  /// Resets the controller state and restores audio preferences.
  Future<void> _finalize() async {
    if (!isActive) return;
    ++_sessionGeneration;
    _monitoringTimer?.cancel();
    _monitoringTimer = null;
    final subscription = _embeddedSessionSubscription;
    _embeddedSessionSubscription = null;
    await subscription?.cancel();
    GameService.clearOnGameReturnedCallback();
    GameService.clearOnProcessExitCallback();
    WidgetsBinding.instance.removeObserver(this);
    // The engine has released the game: give the menu its controller back
    // before the user reaches for it (see [_reclaimControllers]).
    if (Platform.isIOS &&
        !_preserveNativeAudio &&
        (_phase == GameLaunchPhase.closed || _initializationFailed)) {
      // The next launch awaits _finalization. Do not let a previous core's
      // delayed controller reclaim steal the next core's handlers.
      await _reclaimControllers();
    }
    try {
      // The native session has ended before this route is disposed. Restore
      // audio ownership before resuming any menu voices, including on failure.
      if (!_preserveNativeAudio) {
        await AudioPolicyService().restoreAfterGameSession();
        await MusicPlayerService().resumeAfterGame();
      }
    } catch (error, stack) {
      _log.e(
        '[GameLaunchManager] Could not resume menu audio.',
        error: error,
        stackTrace: stack,
      );
    }
    SfxService().setEnabled(!_preserveNativeAudio && _sfxWasEnabled);
    final shouldSyncCloud = !_initializationFailed && _phase == GameLaunchPhase.closed;
    _phase = null;
    _canDismiss = false;
    _isClosing = false;
    _closeFailureKey = null;
    _activeEmulatorExe = null;
    _sfxWasEnabled = true;
    _resumedBeforeMonitoring = false;
    notifyListeners();
    if (shouldSyncCloud) {
      unawaited(RewindBoxCenterService.syncAfterGameSessionIfEnabled());
    }
    _log.i(
      _preserveNativeAudio
          ? '[GameLaunchManager] Native session quarantined; frontend audio remains paused.'
          : '[GameLaunchManager] Session finalized — music resumed, SFX re-enabled '
                'at ${DateTime.now().toUtc().toIso8601String()}.',
    );
  }

  /// Embedded engines (RPCS3, Dolphin, MeloNX, ARMSX2, libretro) read the
  /// controller in-process through GameController, whose per-pad handler holds
  /// one owner at a time. An engine that keeps or clears it at teardown left
  /// the menu deaf to the controller until it was reconnected.
  Future<void> _reclaimControllers() async {
    try {
      await Gamepads.reclaim();
      _log.i('[GameLaunchManager] Controller input returned to the menu.');
    } catch (error, stack) {
      _log.e(
        '[GameLaunchManager] Could not return controller input to the menu.',
        error: error,
        stackTrace: stack,
      );
    }
  }

  /// Monitors Android app lifecycle states to detect user return from the emulator.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!Platform.isAndroid) return;
    if (state == AppLifecycleState.resumed && !_isClosing) {
      if (_phase == GameLaunchPhase.launching) {
        _resumedBeforeMonitoring = true;
        _log.w(
          '[GameLaunchManager] Android: resumed during launching phase — flagging for close.',
        );
      } else if (_phase == GameLaunchPhase.playing) {
        final generation = _sessionGeneration;
        final emulatorExe = _activeEmulatorExe;
        Future.delayed(const Duration(milliseconds: 800), () {
          if (_isCurrentPlaying(generation, emulatorExe)) {
            _canDismiss = true;
            notifyListeners();
            _log.i(
              '[GameLaunchManager] Android: user returned — canDismiss=true.',
            );
            _triggerClose();
          }
        });
      }
    }
  }

  /// Internal logic to start process monitoring based on the current platform.
  void _startPlatformMonitoring(String? emulatorExe) {
    final generation = _sessionGeneration;
    bool current() => _isCurrentPlaying(generation, emulatorExe);
    if (Platform.isAndroid) {
      GameService.setOnGameReturnedCallback((_) {
        if (current()) _triggerClose();
      });
      return;
    }

    if (Platform.isIOS && emulatorExe == 'ios_armsx2_internal') {
      _embeddedSessionSubscription = Armsx2InternalBridge.sessionEvents.listen((
        event,
      ) {
        if (current()) {
          _log.i(
            '[GameLaunchManager] ARMSX2 native session ended: '
            '${event['reason'] ?? 'unknown'}',
          );
          _triggerClose();
        }
      });
      _log.i('[GameLaunchManager] ARMSX2 uses native session-end monitoring.');
      return;
    }

    if (Platform.isIOS && emulatorExe == 'ios_xenia_internal') {
      _embeddedSessionSubscription = XeniaInternalBridge.sessionEvents.listen((
        event,
      ) {
        if (event['event'] != 'ended') return;
        if (current()) {
          _log.i(
            '[GameLaunchManager] XeniOS native session ended: '
            '${event['reason'] ?? 'unknown'}',
          );
          _triggerClose();
        }
      });
      _log.i('[GameLaunchManager] XeniOS uses native session-end monitoring.');
      return;
    }

    if (Platform.isIOS && emulatorExe == 'ios_hinoki_internal') {
      _embeddedSessionSubscription = HinokiInternalBridge.sessionEvents.listen((
        event,
      ) {
        final kind = event['event'];
        if (kind != 'ended' && kind != 'stopped' && kind != 'error') return;
        if (current()) {
          _log.i(
            '[GameLaunchManager] Hinoki native session ended: '
            '${event['reason'] ?? kind}',
          );
          _triggerClose();
        }
      });
      _log.i('[GameLaunchManager] Hinoki uses native session-end monitoring.');
      return;
    }

    if (Platform.isIOS && emulatorExe == S2ArmInternalService.sessionExecutable) {
      _embeddedSessionSubscription = S2ArmInternalService.sessionEvents
          .map(
            (event) => <String, dynamic>{
              'event': 'ended',
              'code': event.code,
              'reason': event.reason,
            },
          )
          .listen((event) {
            if (current()) {
              _log.i(
                '[GameLaunchManager] S2Arm native session ended: '
                '${event['reason']?.toString().isNotEmpty == true ? event['reason'] : 'unknown'} '
                '(code ${event['code']})',
              );
              _triggerClose();
            }
          });
      // A game can close while its launch reply is still coming back from the native bridge.
      if (current() && !S2ArmInternalService.sessionRunning) _triggerClose();
      _log.i('[GameLaunchManager] S2Arm uses native session-end monitoring.');
      return;
    }

    if (Platform.isIOS && emulatorExe == 'ios_azahar_metal_internal') {
      _embeddedSessionSubscription = AzaharMetalInternalBridge.sessionEvents
          .where((event) => event['event'] == 'ended')
          .listen((event) {
            if (current()) {
              _log.i(
                '[GameLaunchManager] Azahar Metal native session ended: '
                '${event['reason'] ?? 'unknown'}',
              );
              _triggerClose();
            }
          });
      _startDesktopPolling(emulatorExe, generation);
      _log.i('[GameLaunchManager] Azahar Metal uses native session-end monitoring.');
      return;
    }

    if (Platform.isIOS && emulatorExe == 'ios_beetle_metal_internal') {
      _embeddedSessionSubscription = BeetleMetalInternalBridge.sessionEvents
          .where((event) => event['event'] == 'sessionEnded' || event['event'] == 'ended')
          .listen((event) {
            if (current()) {
              _log.i(
                '[GameLaunchManager] Beetle Metal native session ended: '
                '${event['reason'] ?? 'user'}',
              );
              _triggerClose();
            }
          });
      _startDesktopPolling(emulatorExe, generation);
      _log.i('[GameLaunchManager] Beetle Metal uses native session-end monitoring.');
      return;
    }

    if (Platform.isIOS && emulatorExe == 'ios_desmume_metal_internal') {
      _embeddedSessionSubscription = DesmumeMetalInternalBridge.sessionEvents
          .where((event) => event['event'] == 'sessionEnded' || event['event'] == 'ended')
          .listen((event) {
            if (current()) {
              _log.i(
                '[GameLaunchManager] DeSmuME Metal 4 native session ended: '
                '${event['reason'] ?? 'user'}',
              );
              _triggerClose();
            }
          });
      _startDesktopPolling(emulatorExe, generation);
      _log.i('[GameLaunchManager] DeSmuME Metal 4 uses native session-end monitoring.');
      return;
    }

    if (Platform.isIOS && emulatorExe == 'ios_mupen_metal_internal') {
      _embeddedSessionSubscription = MupenMetalInternalBridge.sessionEvents
          .where((event) => event['event'] == 'sessionEnded' || event['event'] == 'ended')
          .listen((event) {
            if (current()) {
              _log.i(
                '[GameLaunchManager] Mupen64Plus Metal 4 native session ended: '
                '${event['reason'] ?? 'user'}',
              );
              _triggerClose();
            }
          });
      _startDesktopPolling(emulatorExe, generation);
      _log.i('[GameLaunchManager] Mupen64Plus Metal 4 uses native session-end monitoring.');
      return;
    }

    if (Platform.isIOS && emulatorExe == 'ios_libretro_internal') {
      _embeddedSessionSubscription = LibretroInternalBridge.sessionEvents
          .listen((event) {
            if (current()) {
              _log.i(
                '[GameLaunchManager] Libretro native session ended: '
                '${event['reason'] ?? 'unknown'}',
              );
              _triggerClose();
            }
          });
      // Keep polling as a safety net in case the session ended before
      // monitoring subscribed.
      _startDesktopPolling(emulatorExe, generation);
      _log.i('[GameLaunchManager] Libretro uses native session-end monitoring.');
      return;
    }

    if (Platform.isIOS && emulatorExe == 'ios_melonx_internal') {
      _embeddedSessionSubscription = MelonxInternalService.sessionEvents.listen(
        (event) async {
          if (!current()) return;
          _monitoringTimer?.cancel();
          _monitoringTimer = null;
          _log.i(
            '[GameLaunchManager] MeloNX native session ended: '
            '${event['reason'] ?? 'unknown'}',
          );
          await _recordNativeQuarantine(emulatorExe, generation);
          if (current()) _triggerClose();
        },
      );
      // Keep polling as a safety net in case the session ended before
      // monitoring subscribed or without a channel notification.
      _startDesktopPolling(emulatorExe, generation);
      _log.i('[GameLaunchManager] MeloNX uses native session-end monitoring.');
      return;
    }

    GameService.setOnProcessExitCallback(() {
      if (current()) _triggerClose();
    });
    _startDesktopPolling(emulatorExe, generation);
  }

  /// MeloNX can return from a run while keeping native resources rooted until
  /// RewindBox restarts. The game has ended: close its route, but hold it on
  /// that explanation and keep frontend audio paused, as for a quarantined
  /// initialization.
  Future<void> _recordNativeQuarantine(String? emulatorExe, int generation) async {
    if (emulatorExe != 'ios_melonx_internal' ||
        !_isCurrentPlaying(generation, emulatorExe)) return;
    if (!await MelonxInternalService.refreshSessionQuarantine()) return;
    if (!_isCurrentPlaying(generation, emulatorExe)) return;
    _preserveNativeAudio = true;
    _closeFailureKey = 'quarantined';
    _log.w(
      '[GameLaunchManager] MeloNX ended with retained native resources; '
      'RewindBox must restart before another Switch session.',
    );
  }

  /// Periodically polls the OS process list on desktop platforms to detect emulator exit.
  void _startDesktopPolling(String? emulatorExe, int generation) {
    _monitoringTimer = Timer(const Duration(seconds: 2), () {
      if (!_isCurrentPlaying(generation, emulatorExe)) return;
      var checking = false;
      _monitoringTimer = Timer.periodic(const Duration(seconds: 2), (
        timer,
      ) async {
        if (!_isCurrentPlaying(generation, emulatorExe)) {
          timer.cancel();
          return;
        }
        if (checking) return;
        checking = true;
        try {
          final running = await GameService.isEmulatorRunning(emulatorExe);
          if (!_isCurrentPlaying(generation, emulatorExe)) return;
          if (!running) {
            timer.cancel();
            await _recordNativeQuarantine(emulatorExe, generation);
            if (_isCurrentPlaying(generation, emulatorExe)) _triggerClose();
          }
        } catch (e) {
          timer.cancel();
          if (!_isCurrentPlaying(generation, emulatorExe)) return;
          _log.e('[GameLaunchManager] Emulator polling error: $e');
          _triggerClose();
        } finally {
          checking = false;
        }
      });
    });
  }
}
