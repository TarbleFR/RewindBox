import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// Availability probe for the embedded native Apple Metal Nintendo 3DS core.
class AzaharMetalAvailability {
  const AzaharMetalAvailability({
    required this.available,
    required this.frameworkPresent,
    required this.metalDevice,
    required this.jitHelperPresent,
    required this.abiVersion,
    this.metal4Supported = false,
    this.metalfxSpatialSupported = false,
    this.metalfxFiSupported = false,
  });

  final bool available;
  final bool frameworkPresent;
  final String metalDevice;
  final bool jitHelperPresent;
  final int abiVersion;
  final bool metal4Supported;
  final bool metalfxSpatialSupported;
  final bool metalfxFiSupported;

  static const AzaharMetalAvailability unavailable = AzaharMetalAvailability(
    available: false,
    frameworkPresent: false,
    metalDevice: '',
    jitHelperPresent: false,
    abiVersion: 0,
    metal4Supported: false,
    metalfxSpatialSupported: false,
    metalfxFiSupported: false,
  );
}

/// Callback for native-to-Dart method channel requests (e.g. unified 3DS cheats catalog).
typedef AzaharMetalNativeCallHandler = Future<dynamic> Function(
  String method,
  Map<String, dynamic> arguments,
);

/// Typed Dart bridge to [AzaharMetalInternalBridgePlugin] (iOS arm64 native Metal).
abstract final class AzaharMetalInternalBridge {
  static const MethodChannel _channel = MethodChannel(
    'neostation/azahar_metal_internal',
  );
  static const EventChannel _events = EventChannel(
    'neostation/azahar_metal_internal/events',
  );

  static Stream<Map<String, dynamic>>? _sessionEvents;

  static void setNativeCallHandler(AzaharMetalNativeCallHandler? handler) {
    if (!Platform.isIOS) return;
    if (handler == null) {
      _channel.setMethodCallHandler(null);
      return;
    }
    _channel.setMethodCallHandler((MethodCall call) async {
      final raw = call.arguments;
      final args = raw is Map
          ? Map<String, dynamic>.from(raw)
          : <String, dynamic>{};
      return handler(call.method, args);
    });
  }

  static Stream<Map<String, dynamic>> get sessionEvents {
    if (!Platform.isIOS) {
      return const Stream<Map<String, dynamic>>.empty();
    }
    return _sessionEvents ??= _events
        .receiveBroadcastStream()
        .where((Object? event) => event is Map)
        .map(
          (Object? event) =>
              Map<String, dynamic>.from(event! as Map<Object?, Object?>),
        );
  }

  static Future<AzaharMetalAvailability> availability() async {
    if (!Platform.isIOS) return AzaharMetalAvailability.unavailable;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'isAvailable',
      );
      if (raw == null) return AzaharMetalAvailability.unavailable;
      return AzaharMetalAvailability(
        available: raw['available'] == true,
        frameworkPresent: raw['frameworkPresent'] == true,
        metalDevice: raw['metalDevice']?.toString() ?? '',
        jitHelperPresent: raw['jitHelperPresent'] == true,
        abiVersion: (raw['abiVersion'] as num?)?.toInt() ?? 0,
        metal4Supported: raw['metal4Supported'] == true,
        metalfxSpatialSupported: raw['metalfxSpatialSupported'] == true,
        metalfxFiSupported: raw['metalfxFiSupported'] == true,
      );
    } on PlatformException {
      return AzaharMetalAvailability.unavailable;
    } on MissingPluginException {
      return AzaharMetalAvailability.unavailable;
    }
  }

  static Future<bool> isSessionActive() async {
    if (!Platform.isIOS) return false;
    try {
      return await _channel.invokeMethod<bool>('isSessionActive') == true;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>> prepareJit({
    required String pairingFilePath,
    int bytes = 128 * 1024 * 1024,
  }) async {
    if (!Platform.isIOS) return <String, dynamic>{'success': false};
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'prepareJit',
      <String, Object?>{
        'pairingFilePath': pairingFilePath,
        'bytes': bytes,
      },
    );
    return raw ?? <String, dynamic>{'success': false};
  }

  static Future<void> releaseJit() async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('releaseJit');
    } catch (_) {}
  }

  static Future<Map<String, dynamic>> launch(Map<String, Object?> request) async {
    if (!Platform.isIOS) {
      return <String, dynamic>{
        'success': false,
        'code': 'UNSUPPORTED_PLATFORM',
        'message': 'Azahar Metal is available on iOS only.',
      };
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>('launch', request);
    return raw ??
        <String, dynamic>{
          'success': false,
          'code': 'EMPTY_RESPONSE',
          'message': 'Empty response from AzaharMetalInternalBridgePlugin.',
        };
  }

  static Future<void> stop() async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }
}
