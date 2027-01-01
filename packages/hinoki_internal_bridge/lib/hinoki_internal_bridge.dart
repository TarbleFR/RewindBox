import 'dart:async';

import 'package:flutter/services.dart';

/// Why the embedded Hinoki (PS Vita) engine can or cannot run on this device and build.
enum HinokiRuntimeState {
  /// iOS 18 or later and HinokiCore.framework with the expected ABI.
  ready,

  /// Not iOS (the bridge has no implementation there).
  unsupportedPlatform,

  /// This RewindBox build does not include HinokiCore.framework.
  engineMissing,

  /// The framework is there but exposes another ABI version.
  abiMismatch,

  /// The framework is there but dyld could not load it ([detail]).
  coreLoadFailed,
}

class HinokiRuntimeAvailability {
  const HinokiRuntimeAvailability(
    this.state, {
    this.osVersion,
    this.sourceRevision,
    this.detail,
  });

  factory HinokiRuntimeAvailability.fromMap(Map<String, dynamic> map) {
    final name = map['state']?.toString();
    final state = HinokiRuntimeState.values.firstWhere(
      (value) => value.name == name,
      orElse: () => HinokiRuntimeState.engineMissing,
    );
    return HinokiRuntimeAvailability(
      state,
      osVersion: map['osVersion']?.toString(),
      sourceRevision: map['sourceRevision']?.toString(),
      detail: map['detail']?.toString(),
    );
  }

  final HinokiRuntimeState state;
  final String? osVersion;
  final String? sourceRevision;
  final String? detail;

  bool get ready => state == HinokiRuntimeState.ready;
}

class HinokiJitState {
  const HinokiJitState({
    required this.needsTool,
    required this.toolAttached,
    required this.csDebugged,
    required this.poolReady,
    required this.requestUnanswered,
    this.handshakeActive = false,
    this.transportProblem,
  });

  factory HinokiJitState.fromMap(Map<String, dynamic> map) => HinokiJitState(
    needsTool: map['needsTool'] == true,
    toolAttached: map['toolAttached'] == true,
    csDebugged: map['csDebugged'] == true,
    poolReady: map['poolReady'] == true,
    requestUnanswered: map['requestUnanswered'] == true,
    handshakeActive: map['handshakeActive'] == true,
    transportProblem: map['transportProblem']?.toString(),
  );

  final bool needsTool;
  final bool toolAttached;
  final bool csDebugged;
  final bool poolReady;
  final bool requestUnanswered;
  final bool handshakeActive;
  final String? transportProblem;

  bool get readyToBoot => !needsTool || poolReady || toolAttached;
}

class HinokiInstalledApp {
  const HinokiInstalledApp({
    required this.titleId,
    required this.title,
    this.appVer = '',
  });

  factory HinokiInstalledApp.fromMap(Map<String, dynamic> map) =>
      HinokiInstalledApp(
        titleId: map['titleId']?.toString() ?? '',
        title: map['title']?.toString() ?? '',
        appVer: map['appVer']?.toString() ?? '',
      );

  final String titleId;
  final String title;
  final String appVer;
}

class HinokiInstallResult {
  const HinokiInstallResult({required this.ok, required this.message});
  final bool ok;
  final String message;
}

/// Flutter side of the in-process Hinoki (PS Vita) bridge.
abstract final class HinokiInternalBridge {
  static const MethodChannel _channel = MethodChannel(
    'rewindbox/hinoki_internal',
  );
  static const MethodChannel _jitChannel = MethodChannel(
    'neostation/hinoki_jit',
  );

  static final StreamController<Map<String, dynamic>> _sessionEvents =
      StreamController<Map<String, dynamic>>.broadcast();
  static final StreamController<Map<String, String>> _settingChanges =
      StreamController<Map<String, String>>.broadcast();
  static final StreamController<String> _overlayChanges =
      StreamController<String>.broadcast();
  static bool _handlerInstalled = false;

  static void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      final arguments = call.arguments;
      switch (call.method) {
        case 'sessionEvent':
          _sessionEvents.add(
            arguments is Map
                ? Map<String, dynamic>.from(arguments)
                : const <String, dynamic>{'event': 'unknown'},
          );
        case 'settingChanged':
          if (arguments is Map &&
              arguments['key'] is String &&
              arguments['value'] is String) {
            _settingChanges.add(<String, String>{
              'key': arguments['key'] as String,
              'value': arguments['value'] as String,
            });
          }
        case 'overlayChanged':
          if (arguments is Map && arguments['level'] is String) {
            _overlayChanges.add(arguments['level'] as String);
          }
      }
      return null;
    });
  }

  static Stream<Map<String, dynamic>> get sessionEvents {
    _ensureHandler();
    return _sessionEvents.stream;
  }

  static Stream<Map<String, String>> get settingChanges {
    _ensureHandler();
    return _settingChanges.stream;
  }

  static Stream<String> get overlayChanges {
    _ensureHandler();
    return _overlayChanges.stream;
  }

  static Future<HinokiRuntimeAvailability> availability({
    required bool isIOS,
  }) async {
    if (!isIOS) {
      return const HinokiRuntimeAvailability(
        HinokiRuntimeState.unsupportedPlatform,
      );
    }
    _ensureHandler();
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>(
        'availability',
      );
      if (map == null) {
        return const HinokiRuntimeAvailability(
          HinokiRuntimeState.engineMissing,
        );
      }
      return HinokiRuntimeAvailability.fromMap(map);
    } on MissingPluginException {
      return const HinokiRuntimeAvailability(HinokiRuntimeState.engineMissing);
    } on PlatformException catch (error) {
      return HinokiRuntimeAvailability(
        HinokiRuntimeState.coreLoadFailed,
        detail: error.message,
      );
    }
  }

  static Future<HinokiJitState?> jitState() async {
    _ensureHandler();
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>('jitState');
      return map == null ? null : HinokiJitState.fromMap(map);
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>> prepareJit({
    required String pairingFilePath,
    required bool requiresCoreHandshake,
  }) async {
    try {
      final result = await _jitChannel
          .invokeMapMethod<String, dynamic>('prepareJit', <String, Object?>{
            'pairingFilePath': pairingFilePath,
            'requiresCoreHandshake': requiresCoreHandshake,
          });
      return Map<String, dynamic>.from(result ?? const {});
    } on MissingPluginException {
      return const <String, dynamic>{
        'success': false,
        'message': 'engineMissing',
      };
    }
  }

  static Future<Map<String, dynamic>> completeJit() async {
    try {
      final result = await _jitChannel.invokeMapMethod<String, dynamic>(
        'completeJit',
      );
      return Map<String, dynamic>.from(result ?? const {});
    } on MissingPluginException {
      return const <String, dynamic>{
        'success': false,
        'message': 'engineMissing',
      };
    }
  }

  static Future<void> abortJit() async {
    _ensureHandler();
    try {
      await _channel.invokeMethod<void>('abortJit');
    } on MissingPluginException {
      // No bridge, no transaction.
    }
  }

  static Future<Map<String, dynamic>> prepareJitPool() async {
    _ensureHandler();
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'prepareJitPool',
      );
      return Map<String, dynamic>.from(
        result ?? const <String, dynamic>{'ok': false, 'error': 'emptyResponse'},
      );
    } catch (error) {
      return <String, dynamic>{'ok': false, 'error': error.toString()};
    }
  }

  static Future<bool> prepare({
    required String storageRoot,
    required String vitaRoot,
    required String cacheRoot,
    Map<String, String> settings = const <String, String>{},
  }) async {
    _ensureHandler();
    final map = await _channel.invokeMapMethod<String, dynamic>('prepare', {
      'storageRoot': storageRoot,
      'vitaRoot': vitaRoot,
      'cacheRoot': cacheRoot,
      'settings': settings,
    });
    return map?['ok'] == true;
  }

  static Future<bool> firmwareInstalled({
    required String storageRoot,
    required String vitaRoot,
    required String cacheRoot,
  }) async {
    _ensureHandler();
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>(
        'firmwareInstalled',
        {
          'storageRoot': storageRoot,
          'vitaRoot': vitaRoot,
          'cacheRoot': cacheRoot,
        },
      );
      return map?['installed'] == true;
    } catch (_) {
      return false;
    }
  }

  static Future<List<HinokiInstalledApp>> installedApps({
    required String storageRoot,
    required String vitaRoot,
    required String cacheRoot,
  }) async {
    _ensureHandler();
    try {
      final list = await _channel.invokeListMethod<dynamic>('installedApps', {
        'storageRoot': storageRoot,
        'vitaRoot': vitaRoot,
        'cacheRoot': cacheRoot,
      });
      if (list == null) return const <HinokiInstalledApp>[];
      return <HinokiInstalledApp>[
        for (final item in list)
          if (item is Map)
            HinokiInstalledApp.fromMap(Map<String, dynamic>.from(item)),
      ];
    } catch (_) {
      return const <HinokiInstalledApp>[];
    }
  }

  static Future<HinokiInstallResult> installContent({
    required String path,
    String zrif = '',
    required String storageRoot,
    required String vitaRoot,
    required String cacheRoot,
  }) async {
    _ensureHandler();
    final map = await _channel.invokeMapMethod<String, dynamic>(
      'installContent',
      {
        'path': path,
        'zrif': zrif,
        'storageRoot': storageRoot,
        'vitaRoot': vitaRoot,
        'cacheRoot': cacheRoot,
      },
    );
    return HinokiInstallResult(
      ok: map?['ok'] == true,
      message: map?['message']?.toString() ?? '',
    );
  }

  static Future<HinokiInstallResult> installZrif({
    required String zrif,
    required String storageRoot,
    required String vitaRoot,
    required String cacheRoot,
  }) async {
    _ensureHandler();
    final map = await _channel.invokeMapMethod<String, dynamic>(
      'installZrif',
      {
        'zrif': zrif,
        'storageRoot': storageRoot,
        'vitaRoot': vitaRoot,
        'cacheRoot': cacheRoot,
      },
    );
    return HinokiInstallResult(
      ok: map?['ok'] == true,
      message: map?['message']?.toString() ?? '',
    );
  }

  static Future<Map<String, dynamic>> launch({
    required String titleId,
    required String storageRoot,
    required String vitaRoot,
    required String cacheRoot,
    required Map<String, String> settings,
    required String overlay,
    required Map<String, String> texts,
    String title = '',
    String locale = 'en',
  }) async {
    _ensureHandler();
    final map = await _channel.invokeMapMethod<String, dynamic>('launch', {
      'titleId': titleId,
      'title': title,
      'locale': locale,
      'storageRoot': storageRoot,
      'vitaRoot': vitaRoot,
      'cacheRoot': cacheRoot,
      'settings': settings,
      'overlay': overlay,
      'texts': texts,
    });
    return map ?? const <String, dynamic>{'ok': false, 'error': 'launchFailed'};
  }

  static Future<void> stop() async {
    _ensureHandler();
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }

  static Future<String?> takePreviousLaunchJournal(String storageRoot) async {
    _ensureHandler();
    try {
      return await _channel.invokeMethod<String>(
        'takePreviousLaunchJournal',
        {'storageRoot': storageRoot},
      );
    } catch (_) {
      return null;
    }
  }
}
