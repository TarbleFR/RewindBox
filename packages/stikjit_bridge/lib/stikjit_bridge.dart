import 'package:flutter/services.dart';

class StikjitBridge {
  StikjitBridge._();

  static const MethodChannel _channel = MethodChannel('neostation/stikjit');
  static const EventChannel _pairingEventsChannel = EventChannel(
    'neostation/stikjit/pairing_events',
  );

  static Stream<OnDevicePairingEvent>? _pairingEvents;

  static Future<LocalDevVpnRouteState> probeLocalDevVpnRoute() async {
    final raw = await _channel.invokeMethod<Object?>('probeLocalDevVpnRoute');
    if (raw is! Map) {
      throw StateError('LocalDevVPN route probe returned an invalid response.');
    }
    final state = LocalDevVpnRouteState.fromMap(Map<String, dynamic>.from(raw));
    if (!state.reachable ||
        state.host != LocalDevVpnRouteState.expectedHost ||
        state.port != LocalDevVpnRouteState.expectedPort) {
      throw PlatformException(
        code: 'localdevvpn_route_unavailable',
        message:
            'LocalDevVPN did not expose RemotePairing at '
            '${LocalDevVpnRouteState.expectedHost}:'
            '${LocalDevVpnRouteState.expectedPort} '
            '(state=${state.state}, elapsedMs=${state.elapsedMs}).',
        details: raw,
      );
    }
    return state;
  }

  static Future<OnDevicePairingCapabilities>
  getOnDevicePairingCapabilities() async {
    try {
      final raw = await _channel.invokeMethod<Object?>(
        'getOnDevicePairingCapabilities',
      );
      if (raw is Map) {
        return OnDevicePairingCapabilities.fromMap(
          Map<String, dynamic>.from(raw),
        );
      }
    } catch (_) {
      // Unsupported platform or test binding without native handler.
    }
    return const OnDevicePairingCapabilities(
      supported: false,
      iosMajorVersion: 0,
      iosVersion: '',
      ffiBundled: false,
      active: false,
    );
  }

  static Stream<OnDevicePairingEvent> get onDevicePairingEvents {
    return _pairingEvents ??= _pairingEventsChannel
        .receiveBroadcastStream()
        .where((event) => event is Map)
        .map(
          (event) => OnDevicePairingEvent.fromMap(
            Map<String, dynamic>.from(event as Map),
          ),
        );
  }

  static Future<void> startOnDevicePairing({
    String hostName = 'RewindBox',
    String? localizedPinTitle,
    String? localizedPinBody,
    String? localizedDoneTitle,
    String? localizedDoneBody,
    String? localizedLiveSubtitle,
  }) async {
    await _channel.invokeMethod<Object?>('startOnDevicePairing', <String, Object?>{
      'hostName': hostName,
      if (localizedPinTitle != null) 'localizedPinTitle': localizedPinTitle,
      if (localizedPinBody != null) 'localizedPinBody': localizedPinBody,
      if (localizedDoneTitle != null) 'localizedDoneTitle': localizedDoneTitle,
      if (localizedDoneBody != null) 'localizedDoneBody': localizedDoneBody,
      if (localizedLiveSubtitle != null)
        'localizedLiveSubtitle': localizedLiveSubtitle,
    });
  }

  static Future<void> cancelOnDevicePairing() async {
    try {
      await _channel.invokeMethod<Object?>('cancelOnDevicePairing');
    } catch (_) {
      // Best-effort cancellation on screen disposal.
    }
  }

  static Future<void> openSystemSettings() async {
    try {
      await _channel.invokeMethod<Object?>('openSystemSettings');
    } catch (_) {}
  }
}

class OnDevicePairingCapabilities {
  const OnDevicePairingCapabilities({
    required this.supported,
    required this.iosMajorVersion,
    required this.iosVersion,
    required this.ffiBundled,
    required this.active,
  });

  factory OnDevicePairingCapabilities.fromMap(Map<String, dynamic> data) =>
      OnDevicePairingCapabilities(
        supported: data['supported'] == true,
        iosMajorVersion: (data['iosMajorVersion'] as num?)?.toInt() ?? 0,
        iosVersion: data['iosVersion']?.toString() ?? '',
        ffiBundled: data['ffiBundled'] == true,
        active: data['active'] == true,
      );

  final bool supported;
  final int iosMajorVersion;
  final String iosVersion;
  final bool ffiBundled;
  final bool active;
}

class OnDevicePairingEvent {
  const OnDevicePairingEvent({
    required this.phase,
    this.pin,
    this.installed = false,
    this.errorCode,
    this.errorMessage,
  });

  factory OnDevicePairingEvent.fromMap(Map<String, dynamic> data) =>
      OnDevicePairingEvent(
        phase: data['phase']?.toString() ?? 'unknown',
        pin: data['pin']?.toString(),
        installed: data['installed'] == true,
        errorCode: data['errorCode']?.toString(),
        errorMessage: data['errorMessage']?.toString(),
      );

  final String phase;
  final String? pin;
  final bool installed;
  final String? errorCode;
  final String? errorMessage;
}

class LocalDevVpnRouteState {
  const LocalDevVpnRouteState({
    required this.reachable,
    required this.host,
    required this.port,
    required this.elapsedMs,
    required this.state,
    required this.networkState,
    this.errorDomain,
    this.errorCode,
    this.errorDescription,
  });

  factory LocalDevVpnRouteState.fromMap(Map<String, dynamic> data) =>
      LocalDevVpnRouteState(
        reachable: data['reachable'] == true,
        host: data['host']?.toString() ?? '',
        port: (data['port'] as num?)?.toInt() ?? 0,
        elapsedMs: (data['elapsedMs'] as num?)?.toInt() ?? 0,
        state: data['state']?.toString() ?? 'unknown',
        networkState: data['networkState']?.toString() ?? 'unknown',
        errorDomain: data['errorDomain']?.toString(),
        errorCode: data['errorCode']?.toString(),
        errorDescription: data['errorDescription']?.toString(),
      );

  static const expectedHost = '10.7.0.1';
  static const expectedPort = 49152;

  final bool reachable;
  final String host;
  final int port;
  final int elapsedMs;
  final String state;
  final String networkState;
  final String? errorDomain;
  final String? errorCode;
  final String? errorDescription;
}
