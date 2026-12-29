import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// Availability & Apple Metal hardware capability probe for RewindBox's standalone
/// native Apple Metal 4 Nintendo 64 engine (`MupenMetalCore.framework`).
class MupenMetalAvailability {
  const MupenMetalAvailability({
    required this.available,
    required this.frameworkPresent,
    required this.metalDevice,
    this.metal4Supported = false,
    required this.jitHelperPresent,
    required this.abiVersion,
    required this.metalfxSpatialSupported,
    required this.metalfxFiSupported,
    this.maxMsaaSamples = 4,
    this.coreVersion = '',
  });

  final bool available;
  final bool frameworkPresent;
  final String metalDevice;
  final bool metal4Supported;
  final bool jitHelperPresent;
  final int abiVersion;
  final bool metalfxSpatialSupported;
  final bool metalfxFiSupported;
  final int maxMsaaSamples;
  final String coreVersion;

  static const MupenMetalAvailability unavailable = MupenMetalAvailability(
    available: false,
    frameworkPresent: false,
    metalDevice: '',
    metal4Supported: false,
    jitHelperPresent: false,
    abiVersion: 0,
    metalfxSpatialSupported: false,
    metalfxFiSupported: false,
    maxMsaaSamples: 1,
    coreVersion: '',
  );
}

/// Typed Dart bridge to [MupenMetalInternalBridgePlugin] (iOS arm64 native Metal 4).
abstract final class MupenMetalInternalBridge {
  static const MethodChannel _channel = MethodChannel(
    'neostation/mupen_metal_internal',
  );
  static const EventChannel _events = EventChannel(
    'neostation/mupen_metal_internal/events',
  );

  static Stream<Map<String, dynamic>>? _sessionEvents;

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

  static Future<MupenMetalAvailability> availability() async {
    if (!Platform.isIOS) return MupenMetalAvailability.unavailable;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'isAvailable',
      );
      if (raw == null) return MupenMetalAvailability.unavailable;
      return MupenMetalAvailability(
        available: raw['available'] == true,
        frameworkPresent: raw['frameworkPresent'] == true,
        metalDevice: raw['metalDevice']?.toString() ?? '',
        metal4Supported: raw['metal4Supported'] == true,
        jitHelperPresent: raw['jitHelperPresent'] == true,
        abiVersion: (raw['abiVersion'] as num?)?.toInt() ?? 0,
        metalfxSpatialSupported: raw['metalfxSpatialSupported'] == true,
        metalfxFiSupported: raw['metalfxFiSupported'] == true,
        maxMsaaSamples: (raw['maxMsaaSamples'] as num?)?.toInt() ?? 4,
        coreVersion: raw['coreVersion']?.toString() ?? '',
      );
    } on PlatformException {
      return MupenMetalAvailability.unavailable;
    } on MissingPluginException {
      return MupenMetalAvailability.unavailable;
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
    int bytes = 32 * 1024 * 1024,
  }) async {
    if (!Platform.isIOS) return <String, dynamic>{'success': false};
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'prepareJit',
      <String, Object?>{'pairingFilePath': pairingFilePath, 'bytes': bytes},
    );
    return raw ?? <String, dynamic>{'success': false};
  }

  static Future<void> releaseJit() async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('releaseJit');
    } catch (_) {}
  }

  static Future<Map<String, dynamic>> launch(
    Map<String, Object?> request,
  ) async {
    if (!Platform.isIOS) {
      return <String, dynamic>{
        'success': false,
        'code': 'UNSUPPORTED_PLATFORM',
        'message': 'Mupen64Plus Metal 4 is available on iOS only.',
      };
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'launch',
      request,
    );
    return raw ??
        <String, dynamic>{
          'success': false,
          'code': 'EMPTY_RESPONSE',
          'message': 'Empty response from MupenMetalInternalBridgePlugin.',
        };
  }

  static Future<void> updateGraphicsConfig(Map<String, Object?> config) async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('updateGraphicsConfig', config);
    } catch (_) {}
  }

  static Future<void> flushSave() async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('flushSave');
    } catch (_) {}
  }

  static Future<Map<String, dynamic>> getStats() async {
    if (!Platform.isIOS) return <String, dynamic>{};
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('getStats');
      return raw ?? <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  static Future<void> stop() async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }
}
