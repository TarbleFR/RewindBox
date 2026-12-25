import 'package:flutter/services.dart' show PlatformException;

import 'local_dev_vpn_route_service.dart';

/// What the user has to put right before an embedded engine that needs JIT
/// (PlayStation 2, PlayStation 3, GameCube/Wii, Switch, Switch 2, Xbox 360)
/// can start.
///
/// The engines share one JIT route (the pairing file of the device and
/// the LocalDevVPN loopback) and their native bridges report its failures
/// with the same English sentences. A launch that failed used to show that
/// English sentence, or only "the operation failed": the user could not
/// tell a VPN that is off from a missing file, an expired pairing file, or
/// an installation that can never run JIT.
enum LaunchPrerequisite {
  /// LocalDevVPN is not connected: its RemotePairing route does not answer.
  localDevVpn('localDevVpn'),

  /// The pairing file of the device is missing, unreadable or was not chosen.
  pairingFile('pairingFile'),

  /// The pairing file appears expired, corrupted, or rejected by this iPhone.
  pairingFileExpired('pairingFileExpired'),

  /// The installation was signed without `get-task-allow`: no JIT at all.
  developmentSignature('developmentSignature'),

  /// The JIT route needs iOS 17.4 or later.
  iosVersion('iosVersion'),

  /// Another launch is still preparing the JIT.
  jitBusy('jitBusy'),

  /// The JIT helper could not start, or left the process without JIT.
  jitHelper('jitHelper');

  const LaunchPrerequisite(this.key);

  /// The `LaunchPrerequisiteLocale` key of its sentence.
  final String key;
}

abstract final class LaunchPrerequisites {
  static const List<String> _missingPairingMarkers = <String>[
    'no stored pairing',
    'pairing file is missing',
    'pairing file not found',
    'import a pairing file',
    'missing pairing',
    'pairing_file_missing',
  ];

  static const List<String> _expiredPairingMarkers = <String>[
    'pairing_format_invalid',
    'pairing_file_invalid',
    'pairing file invalid',
    'invalid pairing',
    'pairing rejected',
    'pairing expired',
    'expired pairing',
    'failed to parse pairing',
    'failed to load pairing',
    'bad pairing',
    'pair_verify',
    'pair verify',
    'invalidhostid',
    'invalid host',
    'peer rejected',
    'authentication failed',
    'unauthorized',
    'tls_psk',
    'handshake',
    'srp',
    'ed25519',
    'passcode',
    'rp_pairing',
  ];

  static const List<String> _postRouteAttachFailureMarkers = <String>[
    'preparationfailed',
    'unreachable',
    'timeout',
    'timed out',
    'broken pipe',
    'connection reset',
    'unexpected eof',
    'eof',
    'did not attach',
    'could not attach',
    'detached without jit',
    'jit_preparation_timeout',
    'helper',
    'remotepairing',
    'rsd',
    'developer disk image',
    'stikjit',
    'attach failed',
    'connection refused',
    'socket',
    'closed',
  ];

  /// The prerequisite [error] points to, or null when it names none (the
  /// caller then keeps its own text).
  static LaunchPrerequisite? classify(Object? error) {
    if (error == null) return null;
    if (error is LocalDevVpnRouteException) {
      return error.code == 'unsupported_platform' ? null : LaunchPrerequisite.localDevVpn;
    }
    if (error is PlatformException) {
      if (error.code.startsWith('localdevvpn_route')) return LaunchPrerequisite.localDevVpn;
      return classifyText('${error.code} ${error.message ?? ''}');
    }
    return classifyText('$error');
  }

  /// [classify] for the text of a failure: a native message, a diagnostic
  /// line or an exception printed as text. The phrases are the ones the
  /// native JIT bridges and the route probe write
  /// (test/launch_prerequisites_test.dart reads them in those sources).
  static LaunchPrerequisite? classifyText(String? text) {
    if (text == null) return null;
    final lower = text.toLowerCase();
    if (lower.isEmpty) return null;
    if (lower.contains('get-task-allow')) return LaunchPrerequisite.developmentSignature;
    if (lower.contains('requires ios 17.4')) return LaunchPrerequisite.iosVersion;
    if (_missingPairingMarkers.any(lower.contains)) return LaunchPrerequisite.pairingFile;
    if (_expiredPairingMarkers.any(lower.contains)) {
      return LaunchPrerequisite.pairingFileExpired;
    }
    if (lower.contains('localdevvpn')) return LaunchPrerequisite.localDevVpn;
    if (lower.replaceAll('remotepairing', '').contains('pairing')) {
      if (lower.contains('invalid') ||
          lower.contains('expired') ||
          lower.contains('reject') ||
          lower.contains('corrupt') ||
          lower.contains('malformed')) {
        return LaunchPrerequisite.pairingFileExpired;
      }
      return LaunchPrerequisite.pairingFile;
    }
    if (lower.contains('jit operation is already running') || lower.contains('launch is already active')) {
      return LaunchPrerequisite.jitBusy;
    }
    if (lower.contains('jit helper') ||
        lower.contains('stikjit detached') ||
        lower.contains('jit attachment failed') ||
        lower.contains('no longer has jit authorization')) {
      return LaunchPrerequisite.jitHelper;
    }
    return null;
  }

  /// Classifies a failure occurring AFTER LocalDevVPN (`10.7.0.1:49152`) has
  /// already answered and a stored Pairing File exists.
  ///
  /// When the route is confirmed reachable, subsequent RemotePairing / StikJIT
  /// attach, timeout, or handshake failures are most commonly caused by an
  /// expired or invalidated Pairing File (e.g. after changing the passcode).
  static LaunchPrerequisite? classifyPostRouteFailure(String? text) {
    final direct = classifyText(text);
    if (direct == LaunchPrerequisite.iosVersion ||
        direct == LaunchPrerequisite.developmentSignature ||
        direct == LaunchPrerequisite.jitBusy ||
        direct == LaunchPrerequisite.pairingFile ||
        direct == LaunchPrerequisite.pairingFileExpired) {
      return direct;
    }
    if (text == null) return direct;
    final lower = text.toLowerCase();
    if (_postRouteAttachFailureMarkers.any(lower.contains)) {
      return LaunchPrerequisite.pairingFileExpired;
    }
    return direct;
  }
}
