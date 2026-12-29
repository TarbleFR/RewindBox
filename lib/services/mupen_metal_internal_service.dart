import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:mupen_metal_internal_bridge/mupen_metal_internal_bridge.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/game_model.dart';
import '../models/system_model.dart';
import 'archive_service.dart';
import 'diagnostics_directory.dart';
import 'launch_prerequisites.dart';
import 'libretro_internal_service.dart';
import 'local_dev_vpn_route_service.dart';
import 'logger_service.dart';
import 'pairing_file_service.dart';
import 'retro_achievements_session_service.dart';

/// Nintendo 64 emulation engine selection.
///
/// [libretro] is the default engine (embedded Libretro `mupen64plus_next` core).
/// [metalNative] offers the standalone native Apple Metal 4 engine
/// (`MupenMetalCore.framework`, automatic Metal 3 fallback on iOS 18–25) as a
/// user-selectable second choice sharing canonical `.srm` saves.
enum N64EngineBackend {
  /// Existing embedded Libretro Mupen64Plus-Next core (default).
  libretro,

  /// Standalone Apple Metal 4 native Nintendo 64 engine (opt-in second choice).
  metalNative,
}

/// Complete persisted settings for RewindBox's Mupen64Plus Metal 4 Native N64 engine.
class MupenMetalSettings {
  const MupenMetalSettings({
    this.backend = N64EngineBackend.libretro,
    this.resolutionScale = 4, // 1..12 (default 4x = 1280x960)
    this.aspectMode = 0, // 0=4:3, 1=16:9 Adjusted, 2=16:9 Stretch, 3=Full, 4=Integer
    this.msaaSamples = 0, // 0=Off, 2=2x, 4=4x
    this.bilinearMode = 1, // 0=N64 3-Point, 1=Standard Bilinear (FastTex)
    this.postFilter = 0, // 0=None, 1=Bilinear, 2=CAS, 3=CRT, 4=FXAA, 5=Anime4K
    this.nativeResTexrects = 1, // 0=Off, 1=Optimized, 2=Unoptimized
    this.copyColorToRdram = 2, // 0=Off, 1=Sync, 2=Async
    this.copyDepthToRdram = 2, // 0=Off, 1=FromMem, 2=Software
    this.fbEmulation = true,
    this.hybridFilter = true,
    this.ditheringPattern = true,
    this.hwLighting = false,
    this.lodEmulation = true,
    this.metalfxSpatial = false,
    this.frameInterpMode = 0, // 0=Off, 1=MetalFX FI (iOS 26+)
    this.frameInterpTargetHz = 120,
    this.sharpness = 0.35,
    this.saturation = 1.0,
    this.brightness = 0.0,
    this.contrast = 1.0,
    this.gamma = 1.0,
    this.cpuMode = 0, // 0=Auto (JIT->Cached), 1=Dynarec JIT, 2=Cached Interp, 3=Pure Interp
    this.rspMode = 0, // 0=HLE, 1=CXD4 LLE
    this.expansionPak = true,
    this.pak1Type = 1, // 0=None, 1=MemPak, 2=Rumble
    this.showHud = true,
  });

  final N64EngineBackend backend;
  final int resolutionScale;
  final int aspectMode;
  final int msaaSamples;
  final int bilinearMode;
  final int postFilter;
  final int nativeResTexrects;
  final int copyColorToRdram;
  final int copyDepthToRdram;
  final bool fbEmulation;
  final bool hybridFilter;
  final bool ditheringPattern;
  final bool hwLighting;
  final bool lodEmulation;
  final bool metalfxSpatial;
  final int frameInterpMode;
  final int frameInterpTargetHz;
  final double sharpness;
  final double saturation;
  final double brightness;
  final double contrast;
  final double gamma;
  final int cpuMode;
  final int rspMode;
  final bool expansionPak;
  final int pak1Type;
  final bool showHud;

  static const MupenMetalSettings defaults = MupenMetalSettings();

  Map<String, Object?> toJson() => <String, Object?>{
    'backend': backend.name,
    'resolutionScale': resolutionScale,
    'aspectMode': aspectMode,
    'msaaSamples': msaaSamples,
    'bilinearMode': bilinearMode,
    'postFilter': postFilter,
    'nativeResTexrects': nativeResTexrects,
    'copyColorToRdram': copyColorToRdram,
    'copyDepthToRdram': copyDepthToRdram,
    'fbEmulation': fbEmulation,
    'hybridFilter': hybridFilter,
    'ditheringPattern': ditheringPattern,
    'hwLighting': hwLighting,
    'lodEmulation': lodEmulation,
    'metalfxSpatial': metalfxSpatial,
    'frameInterpMode': frameInterpMode,
    'frameInterpTargetHz': frameInterpTargetHz,
    'sharpness': sharpness,
    'saturation': saturation,
    'brightness': brightness,
    'contrast': contrast,
    'gamma': gamma,
    'cpuMode': cpuMode,
    'rspMode': rspMode,
    'expansionPak': expansionPak,
    'pak1Type': pak1Type,
    'showHud': showHud,
  };

  factory MupenMetalSettings.fromJson(Map<String, dynamic> j) {
    N64EngineBackend parseBackend(Object? v) {
      final s = v?.toString() ?? '';
      if (s == N64EngineBackend.metalNative.name) {
        return N64EngineBackend.metalNative;
      }
      return N64EngineBackend.libretro;
    }

    int i(String k, int d) => (j[k] as num?)?.toInt() ?? d;
    double f(String k, double d) => (j[k] as num?)?.toDouble() ?? d;
    bool b(String k, bool d) => (j[k] is bool) ? j[k] as bool : d;

    return MupenMetalSettings(
      backend: parseBackend(j['backend']),
      resolutionScale: i('resolutionScale', 4).clamp(1, 12),
      aspectMode: i('aspectMode', 0).clamp(0, 4),
      msaaSamples: switch (i('msaaSamples', 0)) { 2 => 2, 4 => 4, _ => 0 },
      bilinearMode: i('bilinearMode', 1).clamp(0, 1),
      postFilter: i('postFilter', 0).clamp(0, 5),
      nativeResTexrects: i('nativeResTexrects', 1).clamp(0, 2),
      copyColorToRdram: i('copyColorToRdram', 2).clamp(0, 2),
      copyDepthToRdram: i('copyDepthToRdram', 2).clamp(0, 2),
      fbEmulation: b('fbEmulation', true),
      hybridFilter: b('hybridFilter', true),
      ditheringPattern: b('ditheringPattern', true),
      hwLighting: b('hwLighting', false),
      lodEmulation: b('lodEmulation', true),
      metalfxSpatial: b('metalfxSpatial', false),
      frameInterpMode: i('frameInterpMode', 0).clamp(0, 1),
      frameInterpTargetHz: i('frameInterpTargetHz', 120) >= 100 ? 120 : 60,
      sharpness: f('sharpness', 0.35).clamp(0.0, 1.0),
      saturation: f('saturation', 1.0).clamp(0.0, 2.0),
      brightness: f('brightness', 0.0).clamp(-0.5, 0.5),
      contrast: f('contrast', 1.0).clamp(0.5, 2.0),
      gamma: f('gamma', 1.0).clamp(0.5, 2.5),
      cpuMode: i('cpuMode', 0).clamp(0, 3),
      rspMode: i('rspMode', 0).clamp(0, 1),
      expansionPak: b('expansionPak', true),
      pak1Type: i('pak1Type', 1).clamp(0, 2),
      showHud: b('showHud', true),
    );
  }

  MupenMetalSettings copyWith({
    N64EngineBackend? backend,
    int? resolutionScale,
    int? aspectMode,
    int? msaaSamples,
    int? bilinearMode,
    int? postFilter,
    int? nativeResTexrects,
    int? copyColorToRdram,
    int? copyDepthToRdram,
    bool? fbEmulation,
    bool? hybridFilter,
    bool? ditheringPattern,
    bool? hwLighting,
    bool? lodEmulation,
    bool? metalfxSpatial,
    int? frameInterpMode,
    int? frameInterpTargetHz,
    double? sharpness,
    double? saturation,
    double? brightness,
    double? contrast,
    double? gamma,
    int? cpuMode,
    int? rspMode,
    bool? expansionPak,
    int? pak1Type,
    bool? showHud,
  }) {
    return MupenMetalSettings(
      backend: backend ?? this.backend,
      resolutionScale: resolutionScale ?? this.resolutionScale,
      aspectMode: aspectMode ?? this.aspectMode,
      msaaSamples: msaaSamples ?? this.msaaSamples,
      bilinearMode: bilinearMode ?? this.bilinearMode,
      postFilter: postFilter ?? this.postFilter,
      nativeResTexrects: nativeResTexrects ?? this.nativeResTexrects,
      copyColorToRdram: copyColorToRdram ?? this.copyColorToRdram,
      copyDepthToRdram: copyDepthToRdram ?? this.copyDepthToRdram,
      fbEmulation: fbEmulation ?? this.fbEmulation,
      hybridFilter: hybridFilter ?? this.hybridFilter,
      ditheringPattern: ditheringPattern ?? this.ditheringPattern,
      hwLighting: hwLighting ?? this.hwLighting,
      lodEmulation: lodEmulation ?? this.lodEmulation,
      metalfxSpatial: metalfxSpatial ?? this.metalfxSpatial,
      frameInterpMode: frameInterpMode ?? this.frameInterpMode,
      frameInterpTargetHz: frameInterpTargetHz ?? this.frameInterpTargetHz,
      sharpness: sharpness ?? this.sharpness,
      saturation: saturation ?? this.saturation,
      brightness: brightness ?? this.brightness,
      contrast: contrast ?? this.contrast,
      gamma: gamma ?? this.gamma,
      cpuMode: cpuMode ?? this.cpuMode,
      rspMode: rspMode ?? this.rspMode,
      expansionPak: expansionPak ?? this.expansionPak,
      pak1Type: pak1Type ?? this.pak1Type,
      showHud: showHud ?? this.showHud,
    );
  }
}

class MupenMetalLaunchOutcome {
  const MupenMetalLaunchOutcome.ok({
    required this.jitActive,
    required this.resolutionScale,
    required this.coreVersion,
    this.jitPairingExpired = false,
  }) : success = true,
       errorCode = null,
       errorMessage = null,
       technicalDetails = null;

  const MupenMetalLaunchOutcome.failure({
    required this.errorCode,
    required this.errorMessage,
    this.technicalDetails,
  }) : success = false,
       jitActive = false,
       resolutionScale = 1,
       coreVersion = '',
       jitPairingExpired = false;

  final bool success;
  final bool jitActive;
  final int resolutionScale;
  final String coreVersion;
  final bool jitPairingExpired;
  final String? errorCode;
  final String? errorMessage;
  final String? technicalDetails;
}

/// Manages RewindBox's standalone native Apple Metal 4 Nintendo 64 engine
/// (`MupenMetalCore.framework`), available as an opt-in second choice while
/// embedded Libretro `mupen64plus_next` remains the default Nintendo 64 engine
/// sharing canonical `.srm` saves (`Documents/Libretro/Saves`).
abstract final class MupenMetalInternalService {
  static const String sessionExecutable = 'ios_mupen_metal_internal';
  static const String _prefSettingsJson = 'n64_mupen_metal_settings_v1';
  static const String _prefDefaultLibretroMigrated =
      'n64_mupen_metal_default_libretro_v2';
  static const int _jitArenaBytes = 32 * 1024 * 1024;
  static final _log = LoggerService.instance;
  static StreamSubscription<Map<String, dynamic>>? _livePersistSub;

  static void _ensureLiveConfigPersistence() {
    if (_livePersistSub != null || !Platform.isIOS) return;
    _livePersistSub = MupenMetalInternalBridge.sessionEvents.listen((event) {
      if (event['event'] == 'settingsChanged') {
        unawaited(_persistLiveSettingsUpdate(event));
      }
    });
  }

  static Future<void> _persistLiveSettingsUpdate(
    Map<String, dynamic> event,
  ) async {
    try {
      final cur = await loadSettings();
      final updated = cur.copyWith(
        resolutionScale:
            (event['resolutionScale'] as num?)?.toInt().clamp(1, 12) ??
            cur.resolutionScale,
        aspectMode:
            (event['aspectMode'] as num?)?.toInt().clamp(0, 4) ??
            cur.aspectMode,
        msaaSamples: switch ((event['msaaSamples'] as num?)?.toInt()) {
          2 => 2,
          4 => 4,
          0 => 0,
          _ => cur.msaaSamples,
        },
        bilinearMode:
            (event['bilinearMode'] as num?)?.toInt().clamp(0, 1) ??
            cur.bilinearMode,
        postFilter:
            (event['postFilter'] as num?)?.toInt().clamp(0, 5) ??
            cur.postFilter,
        metalfxSpatial: (event['metalfxSpatial'] is bool)
            ? event['metalfxSpatial'] as bool
            : cur.metalfxSpatial,
        frameInterpMode:
            (event['frameInterpMode'] as num?)?.toInt().clamp(0, 1) ??
            cur.frameInterpMode,
        frameInterpTargetHz: (event['frameInterpTargetHz'] as num?) != null
            ? (((event['frameInterpTargetHz'] as num).toInt() >= 100)
                  ? 120
                  : 60)
            : cur.frameInterpTargetHz,
        fbEmulation: (event['fbEmulation'] is bool)
            ? event['fbEmulation'] as bool
            : cur.fbEmulation,
        hybridFilter: (event['hybridFilter'] is bool)
            ? event['hybridFilter'] as bool
            : cur.hybridFilter,
        ditheringPattern: (event['ditheringPattern'] is bool)
            ? event['ditheringPattern'] as bool
            : cur.ditheringPattern,
        lodEmulation: (event['lodEmulation'] is bool)
            ? event['lodEmulation'] as bool
            : cur.lodEmulation,
        nativeResTexrects:
            (event['nativeResTexrects'] as num?)?.toInt().clamp(0, 2) ??
            cur.nativeResTexrects,
        showHud: (event['showHud'] is bool)
            ? event['showHud'] as bool
            : cur.showHud,
      );
      await saveSettings(updated);
    } catch (e) {
      _log.w('[MupenMetal] Failed to persist live quick-menu update: $e');
    }
  }

  static Stream<Map<String, dynamic>> get sessionEvents =>
      MupenMetalInternalBridge.sessionEvents;

  static bool isNintendo64System(SystemModel system) {
    final folder = system.folderName.trim().toLowerCase();
    final name = system.realName.trim().toLowerCase();
    return folder == 'n64' ||
        folder == 'nintendo64' ||
        folder == 'nintendo_64' ||
        name == 'nintendo 64' ||
        name == 'n64';
  }

  static Future<MupenMetalAvailability> availability() =>
      MupenMetalInternalBridge.availability();

  static Future<MupenMetalSettings> loadSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final migrated = prefs.getBool(_prefDefaultLibretroMigrated) ?? false;
      final raw = prefs.getString(_prefSettingsJson);
      if (raw == null || raw.isEmpty) {
        if (!migrated) {
          await prefs.setBool(_prefDefaultLibretroMigrated, true);
        }
        return MupenMetalSettings.defaults;
      }
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        var settings = MupenMetalSettings.fromJson(decoded);
        if (!migrated) {
          if (settings.backend != N64EngineBackend.libretro) {
            settings = settings.copyWith(backend: N64EngineBackend.libretro);
            await prefs.setString(
              _prefSettingsJson,
              jsonEncode(settings.toJson()),
            );
          }
          await prefs.setBool(_prefDefaultLibretroMigrated, true);
        }
        return settings;
      }
      return MupenMetalSettings.defaults;
    } catch (_) {
      return MupenMetalSettings.defaults;
    }
  }

  static Future<void> saveSettings(MupenMetalSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefSettingsJson, jsonEncode(settings.toJson()));
    await prefs.setBool(_prefDefaultLibretroMigrated, true);
  }

  /// True only when Metal 4 Native is explicitly chosen (second choice) AND
  /// `MupenMetalCore.framework` is bundled on this iOS build. Otherwise returns
  /// false so launch uses the default Libretro `mupen64plus_next` core.
  static Future<bool> shouldLaunchMetalNative(SystemModel system) async {
    if (!Platform.isIOS || !isNintendo64System(system)) return false;
    final settings = await loadSettings();
    if (settings.backend != N64EngineBackend.metalNative) return false;
    final probe = await availability();
    return probe.available;
  }

  static Future<Directory> cacheDirectory() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, 'MupenMetal'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Canonical N64 saves folder shared directly with Libretro Mupen64Plus-Next backup.
  static Future<Directory> savesDirectory() =>
      LibretroInternalService.savesDirectory();

  /// Dedicated MupenMetal savestates folder (avoids overwriting LibretroStateCodec wraps).
  static Future<Directory> statesDirectory() async {
    final base = await LibretroInternalService.statesDirectory();
    final dir = Directory(p.join(base.path, 'MupenMetal'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<Map<String, dynamic>> _readBundledIdentity() async {
    try {
      final file = File(
        p.join(
          p.dirname(Platform.resolvedExecutable),
          'MupenMetal-native-identity.json',
        ),
      );
      if (!await file.exists()) return const <String, dynamic>{};
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : const <String, dynamic>{};
    } catch (_) {
      return const <String, dynamic>{};
    }
  }

  static Future<File> liveDebugLogFile() async {
    final dir = await DiagnosticsDirectory.directory(
      system: 'N64',
      service: 'MupenMetal',
    );
    final session = File(p.join(dir.path, 'session.log'));
    final previous = File(p.join(dir.path, 'previous-session.log'));
    try {
      if (await session.exists()) {
        final len = await session.length();
        if (len > 8 * 1024 * 1024) {
          if (await previous.exists()) await previous.delete();
          await session.rename(previous.path);
        }
      }
    } catch (_) {}
    return session;
  }

  static Future<({bool ok, bool pairingExpired})> _tryPrepareJit(
    MupenMetalSettings settings,
  ) async {
    if (!Platform.isIOS) return (ok: false, pairingExpired: false);
    if (settings.cpuMode == 2 || settings.cpuMode == 3) {
      return (ok: false, pairingExpired: false);
    }
    try {
      await LocalDevVpnRouteService.ensureReachable();
    } catch (e) {
      _log.i(
        '[MupenMetal] LocalDevVPN unavailable ($e); falling back to Cached Interpreter.',
      );
      return (ok: false, pairingExpired: false);
    }
    if (!await PairingFileService.hasStoredPairingFile()) {
      _log.i(
        '[MupenMetal] No stored pairing file; falling back to Cached Interpreter.',
      );
      return (ok: false, pairingExpired: false);
    }
    try {
      final pairing = await PairingFileService.storedFile();
      final facts = await MupenMetalInternalBridge.prepareJit(
        pairingFilePath: pairing.path,
        bytes: _jitArenaBytes,
      );
      final ok = facts['success'] == true;
      final detail =
          '${facts['code'] ?? ''} ${facts['failure'] ?? ''} ${facts['message'] ?? ''}';
      _log.i(
        '[MupenMetal] AArch64 32 MiB JIT prepare: success=$ok mode=${facts['mode']} '
        'code=${facts['code'] ?? ''} helper=${facts['helperConnected']} '
        'attached=${facts['pidAttached']} prepared=${facts['prepared']} '
        'probe=${facts['executableProbe']} nonce=${facts['nonceProbe']} '
        'detached=${facts['detached']} completed=${facts['helperCompleted']} '
        'released=${facts['debuggerReleased']} capacity=${facts['capacity']} '
        'ms=${facts['elapsedMs']} ${facts['failure'] ?? ''} ${facts['message'] ?? ''}',
      );
      final expired =
          !ok &&
          LaunchPrerequisites.classifyPostRouteFailure(detail) ==
              LaunchPrerequisite.pairingFileExpired;
      return (ok: ok, pairingExpired: expired);
    } catch (e) {
      _log.w(
        '[MupenMetal] JIT prepare exception ($e); continuing in Cached Interpreter mode.',
      );
      final expired =
          LaunchPrerequisites.classifyPostRouteFailure('$e') ==
          LaunchPrerequisite.pairingFileExpired;
      return (ok: false, pairingExpired: expired);
    }
  }

  static Future<MupenMetalLaunchOutcome> launch({
    required SystemModel system,
    required GameModel game,
    required Locale locale,
  }) async {
    final originalRomPath = (game.romPath ?? '').trim();
    if (originalRomPath.isEmpty || !await File(originalRomPath).exists()) {
      return MupenMetalLaunchOutcome.failure(
        errorCode: 'ROM_MISSING',
        errorMessage: 'Fichier de jeu Nintendo 64 introuvable.',
        technicalDetails: originalRomPath,
      );
    }

    // Native MupenMetalCore extracts .zip directly via bundled minizip; extract .7z via ArchiveService.
    String effectiveRomPath = originalRomPath;
    bool extracted7z = false;
    if (p.extension(originalRomPath).toLowerCase() == '.7z') {
      final extracted = await ArchiveService.extractRom(
        originalRomPath,
        system.folderName,
      );
      if (extracted == null || !await File(extracted).exists()) {
        return MupenMetalLaunchOutcome.failure(
          errorCode: 'ARCHIVE_EXTRACT_FAILED',
          errorMessage: 'Impossible d\'extraire l\'archive 7z Nintendo 64.',
          technicalDetails: originalRomPath,
        );
      }
      effectiveRomPath = extracted;
      extracted7z = true;
    }

    _ensureLiveConfigPersistence();
    final settings = await loadSettings();
    final sysDir = await LibretroInternalService.systemDirectory();
    final savesDir = await savesDirectory();
    final statesDir = await statesDirectory();
    final cacheDir = await cacheDirectory();
    final logFile = await liveDebugLogFile();
    final identity = await _readBundledIdentity();

    final raLaunch = await RetroAchievementsSessionService.shared.prepareLaunch(
      engine: 'mupen_metal',
      system: 'n64',
      core: 'mupen_metal',
      language: locale.toLanguageTag(),
      contentPath: originalRomPath,
    );

    final jitResult = await _tryPrepareJit(settings);
    final jitPrepared = jitResult.ok;

    final title = game.name.trim().isNotEmpty
        ? game.name.trim()
        : p.basenameWithoutExtension(originalRomPath);

    try {
      final utcNow = DateTime.now().toUtc().toIso8601String();
      final header =
          '$utcNow [mupen-metal] identity engine=MupenMetalCore '
          'run=${identity['run'] ?? 'unknown'} artifact=${identity['artifact'] ?? 'unknown'} '
          'fingerprint=${identity['packagedFingerprint'] ?? 'unknown'} '
          'source=${identity['source'] ?? identity['sourceRevision'] ?? 'unknown'} '
          'scale=${settings.resolutionScale}x aspect=${settings.aspectMode} '
          'msaa=${settings.msaaSamples} bilinear=${settings.bilinearMode} '
          'metalfx=${settings.metalfxSpatial} fi=${settings.frameInterpMode} '
          'cpu=${settings.cpuMode} rsp=${settings.rspMode} '
          'jit_prepared=$jitPrepared rom=${p.basename(originalRomPath)}\n';
      await logFile.writeAsString(header, mode: FileMode.append, flush: true);
    } catch (_) {}

    try {
      final res = await MupenMetalInternalBridge.launch(<String, Object?>{
        ...raLaunch,
        'romPath': p.normalize(effectiveRomPath),
        'contentName': p.basenameWithoutExtension(originalRomPath),
        'systemDir': sysDir.path,
        'savesDir': savesDir.path,
        'statesDir': statesDir.path,
        'cacheDir': cacheDir.path,
        'logPath': logFile.path,
        'title': title,
        'locale': locale.toLanguageTag(),
        'uiLocale': locale.toLanguageTag(),
        'graphics': settings.toJson(),
      });

      if (res['success'] == true) {
        if (extracted7z) {
          StreamSubscription<Map<String, dynamic>>? cleanupSub;
          cleanupSub = MupenMetalInternalBridge.sessionEvents.listen((event) {
            if (event['event'] == 'sessionEnded') {
              unawaited(
                ArchiveService.cleanupTempFolder(
                  system.folderName,
                  originalRomPath,
                ),
              );
              unawaited(cleanupSub?.cancel());
            }
          });
        }
        final jitActive =
            res['jitReady'] == true || res['jitActive'] == true || jitPrepared;
        final ver = res['coreVersion']?.toString() ?? 'MupenMetalCore';
        _log.i(
          '[MupenMetal] Session running: $ver engine=MupenMetalCore '
          'fingerprint=${identity['packagedFingerprint'] ?? 'unknown'} '
          'scale=${settings.resolutionScale}x metalfx=${settings.metalfxSpatial} '
          'fi=${settings.frameInterpMode} jit=$jitActive',
        );
        return MupenMetalLaunchOutcome.ok(
          jitActive: jitActive,
          resolutionScale: settings.resolutionScale,
          coreVersion: ver,
          jitPairingExpired: jitResult.pairingExpired,
        );
      }

      await RetroAchievementsSessionService.shared.finishLaunch(raLaunch);
      if (extracted7z) {
        unawaited(
          ArchiveService.cleanupTempFolder(system.folderName, originalRomPath),
        );
      }
      final code = res['code']?.toString() ?? 'LAUNCH_FAILED';
      final msg =
          res['message']?.toString() ??
          'Échec du démarrage Mupen64Plus Metal 4.';
      _log.e('[MupenMetal] Launch failed ($code): $msg');
      return MupenMetalLaunchOutcome.failure(
        errorCode: code,
        errorMessage: msg,
        technicalDetails: 'MupenMetal ($code): $msg',
      );
    } catch (e) {
      await RetroAchievementsSessionService.shared.finishLaunch(raLaunch);
      if (extracted7z) {
        unawaited(
          ArchiveService.cleanupTempFolder(system.folderName, originalRomPath),
        );
      }
      _log.e('[MupenMetal] Launch exception: $e');
      return MupenMetalLaunchOutcome.failure(
        errorCode: 'EXCEPTION',
        errorMessage: 'Erreur inattendue lors du lancement Mupen64Plus Metal 4.',
        technicalDetails: e.toString(),
      );
    }
  }
}
