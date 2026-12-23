import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// Availability & hardware capabilities probe for RewindBox's standalone native
/// Apple Metal PlayStation engine (`BeetleMetalCore.framework`).
class BeetleMetalAvailability {
  const BeetleMetalAvailability({
    required this.available,
    required this.frameworkPresent,
    required this.metalDevice,
    this.metal4Supported = false,
    required this.jitHelperPresent,
    required this.abiVersion,
    required this.metalfxSpatialSupported,
    required this.metalfxFiSupported,
    required this.vtFiSupported,
    required this.slangSupported,
  });

  final bool available;
  final bool frameworkPresent;
  final String metalDevice;
  final bool metal4Supported;
  final bool jitHelperPresent;
  final int abiVersion;
  final bool metalfxSpatialSupported;
  final bool metalfxFiSupported;
  final bool vtFiSupported;
  final bool slangSupported;

  static const BeetleMetalAvailability unavailable = BeetleMetalAvailability(
    available: false,
    frameworkPresent: false,
    metalDevice: '',
    metal4Supported: false,
    jitHelperPresent: false,
    abiVersion: 0,
    metalfxSpatialSupported: false,
    metalfxFiSupported: false,
    vtFiSupported: false,
    slangSupported: false,
  );
}

/// Typed Dart bridge to [BeetleMetalInternalBridgePlugin] (iOS arm64 native Metal).
abstract final class BeetleMetalInternalBridge {
  static const MethodChannel _channel = MethodChannel(
    'neostation/beetle_metal_internal',
  );
  static const EventChannel _events = EventChannel(
    'neostation/beetle_metal_internal/events',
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

  static Future<BeetleMetalAvailability> availability() async {
    if (!Platform.isIOS) return BeetleMetalAvailability.unavailable;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('isAvailable');
      if (raw == null) return BeetleMetalAvailability.unavailable;
      return BeetleMetalAvailability(
        available: raw['available'] == true,
        frameworkPresent: raw['frameworkPresent'] == true,
        metalDevice: raw['metalDevice']?.toString() ?? '',
        metal4Supported: raw['metal4Supported'] == true,
        jitHelperPresent: raw['jitHelperPresent'] == true,
        abiVersion: (raw['abiVersion'] as num?)?.toInt() ?? 0,
        metalfxSpatialSupported: raw['metalfxSpatialSupported'] == true,
        metalfxFiSupported: raw['metalfxFiSupported'] == true,
        vtFiSupported: raw['vtFiSupported'] == true,
        slangSupported: raw['slangSupported'] == true,
      );
    } on PlatformException {
      return BeetleMetalAvailability.unavailable;
    } on MissingPluginException {
      return BeetleMetalAvailability.unavailable;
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
    int bytes = 16 * 1024 * 1024,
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

  static Future<Map<String, dynamic>> launch(Map<String, Object?> request) async {
    if (!Platform.isIOS) {
      return <String, dynamic>{
        'success': false,
        'code': 'UNSUPPORTED_PLATFORM',
        'message': 'Beetle PSX Metal is available on iOS only.',
      };
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>('launch', request);
    return raw ??
        <String, dynamic>{
          'success': false,
          'code': 'EMPTY_RESPONSE',
          'message': 'Empty response from BeetleMetalInternalBridgePlugin.',
        };
  }

  static Future<void> updateGraphicsConfig(Map<String, Object?> config) async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('updateGraphicsConfig', config);
    } catch (_) {}
  }

  static Future<void> stop() async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }

  // ---- Offline Upscale Studio (MetalFX Spatial + Core ML) ----

  static Future<Map<String, dynamic>> upscaleStudioScan({
    required String savesDir,
    required String modelsDir,
  }) async {
    if (!Platform.isIOS) return <String, dynamic>{};
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'upscaleStudioScan',
      <String, Object?>{'savesDir': savesDir, 'modelsDir': modelsDir},
    );
    return raw ?? <String, dynamic>{};
  }

  static Future<Map<String, dynamic>> upscaleStudioImportModel({
    required String sourcePath,
    required String modelsDir,
  }) async {
    if (!Platform.isIOS) return <String, dynamic>{'success': false};
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'upscaleStudioImportModel',
      <String, Object?>{'sourcePath': sourcePath, 'modelsDir': modelsDir},
    );
    return raw ?? <String, dynamic>{'success': false};
  }

  static Future<Map<String, dynamic>> upscaleStudioPreview({
    required String inputPngPath,
    required String backend,
    String? modelPath,
    int scaleFactor = 2,
    required String previewDir,
  }) async {
    if (!Platform.isIOS) return <String, dynamic>{'success': false};
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'upscaleStudioPreview',
      <String, Object?>{
        'inputPngPath': inputPngPath,
        'backend': backend,
        if (modelPath != null) 'modelPath': modelPath,
        'scaleFactor': scaleFactor,
        'previewDir': previewDir,
      },
    );
    return raw ?? <String, dynamic>{'success': false};
  }

  static Future<Map<String, dynamic>> upscaleStudioStartBatch({
    required String dumpDir,
    required String replacementsDir,
    required String backend,
    String? modelPath,
    int scaleFactor = 2,
  }) async {
    if (!Platform.isIOS) return <String, dynamic>{'success': false};
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'upscaleStudioStartBatch',
      <String, Object?>{
        'dumpDir': dumpDir,
        'replacementsDir': replacementsDir,
        'backend': backend,
        if (modelPath != null) 'modelPath': modelPath,
        'scaleFactor': scaleFactor,
      },
    );
    return raw ?? <String, dynamic>{'success': false};
  }

  static Future<void> upscaleStudioCancelBatch() async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('upscaleStudioCancelBatch');
    } catch (_) {}
  }
}
