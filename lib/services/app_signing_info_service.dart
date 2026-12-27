import 'package:external_folder_access/external_folder_access.dart';

/// Urgency level derived from the time remaining until the iOS signing
/// profile or certificate expires.
enum AppSigningUrgency { healthy, warning, critical, expired, unavailable }

/// Evaluated expiration status for the currently installed RewindBox build.
class AppSigningStatus {
  const AppSigningStatus({
    required this.info,
    required this.urgency,
    this.remaining,
    this.remainingDays,
    this.remainingHours,
    this.effectiveExpirationUtc,
    this.creationUtc,
    this.teamName,
    this.profileName,
  });

  final AppSigningInfo info;
  final AppSigningUrgency urgency;
  final Duration? remaining;
  final int? remainingDays;
  final int? remainingHours;
  final DateTime? effectiveExpirationUtc;
  final DateTime? creationUtc;
  final String? teamName;
  final String? profileName;

  bool get hasExpiration =>
      info.hasExpiration &&
      effectiveExpirationUtc != null &&
      urgency != AppSigningUrgency.unavailable;
}

/// Evaluates the embedded iOS provisioning profile expiration for display in
/// RewindBox Center.
abstract final class AppSigningInfoService {
  static AppSigningStatus evaluate(AppSigningInfo info, {DateTime? nowUtc}) {
    final effective = info.effectiveExpirationUtc != null
        ? DateTime.tryParse(info.effectiveExpirationUtc!)?.toUtc()
        : null;
    final created = info.creationUtc != null
        ? DateTime.tryParse(info.creationUtc!)?.toUtc()
        : null;

    if (!info.hasExpiration || effective == null) {
      return AppSigningStatus(
        info: info,
        urgency: AppSigningUrgency.unavailable,
        creationUtc: created,
        teamName: info.teamName,
        profileName: info.profileName,
      );
    }

    final now = (nowUtc ?? DateTime.now()).toUtc();
    final remaining = effective.difference(now);

    final AppSigningUrgency urgency;
    if (remaining <= Duration.zero) {
      urgency = AppSigningUrgency.expired;
    } else if (remaining <= const Duration(hours: 12)) {
      urgency = AppSigningUrgency.critical;
    } else if (remaining <= const Duration(hours: 48)) {
      urgency = AppSigningUrgency.warning;
    } else {
      urgency = AppSigningUrgency.healthy;
    }

    int? remainingDays;
    int? remainingHours;
    if (remaining >= const Duration(hours: 24)) {
      remainingDays = remaining.inDays;
    } else if (remaining > Duration.zero) {
      remainingHours = remaining.inHours;
    }

    return AppSigningStatus(
      info: info,
      urgency: urgency,
      remaining: remaining,
      remainingDays: remainingDays,
      remainingHours: remainingHours,
      effectiveExpirationUtc: effective,
      creationUtc: created,
      teamName: info.teamName,
      profileName: info.profileName,
    );
  }

  /// Loads and evaluates signing info on iOS; returns `null` on non-iOS hosts.
  static Future<AppSigningStatus?> loadCurrent({DateTime? nowUtc}) async {
    final info = await ExternalFolderAccess.getAppSigningInfo();
    if (info == null) return null;
    return evaluate(info, nowUtc: nowUtc);
  }
}
