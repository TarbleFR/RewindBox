import 'dart:io';
import 'dart:ui';

import 'package:azahar_metal_internal_bridge/azahar_metal_internal_bridge.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/game_model.dart';
import '../models/system_model.dart';
import 'libretro_3ds_language.dart';
import 'libretro_internal_service.dart';
import 'local_dev_vpn_route_service.dart';
import 'logger_service.dart';
import 'pairing_file_service.dart';

/// Selected Nintendo 3DS emulation engine during Metal-native validation coexistence.
enum N3dsEngineBackend {
  /// New standalone Apple Metal 3.0 native engine (`AzaharMetalCore.framework`).
  metalNative,

  /// Existing Libretro Azahar core (`azahar_libretro`).
  libretro,
}

/// Persisted user configuration for the standalone Apple Metal 3DS engine.
class AzaharMetalSettings {
  const AzaharMetalSettings({
    required this.backend,
    required this.resolutionScale,
    required this.asyncShaders,
    required this.memorylessDepth,
    required this.bicubicPresent,
    required this.isNew3ds,
    required this.layoutMode,
    required this.swapScreens,
    required this.showHud,
  });

  final N3dsEngineBackend backend;
  final int resolutionScale;
  final bool asyncShaders;
  final bool memorylessDepth;
  final bool bicubicPresent;
  final bool isNew3ds;
  final int layoutMode;
  final bool swapScreens;
  final bool showHud;

  static const AzaharMetalSettings defaults = AzaharMetalSettings(
    backend: N3dsEngineBackend.metalNative,
    resolutionScale: 10,
    asyncShaders: true,
    memorylessDepth: true,
    bicubicPresent: false,
    isNew3ds: true,
    layoutMode: 0,
    swapScreens: false,
    showHud: true,
  );
}

class AzaharMetalLaunchOutcome {
  const AzaharMetalLaunchOutcome.ok({
    required this.jitActive,
    required this.resolutionScale,
    required this.coreVersion,
  }) : success = true,
       errorCode = null,
       errorMessage = null,
       technicalDetails = null;

  const AzaharMetalLaunchOutcome.failure({
    required this.errorCode,
    required this.errorMessage,
    this.technicalDetails,
  }) : success = false,
       jitActive = false,
       resolutionScale = 1,
       coreVersion = '';

  final bool success;
  final bool jitActive;
  final int resolutionScale;
  final String coreVersion;
  final String? errorCode;
  final String? errorMessage;
  final String? technicalDetails;
}

/// Manages RewindBox's standalone native Apple Metal Nintendo 3DS engine
/// (`AzaharMetalCore.framework`), coexisting safely with Libretro Azahar and
/// sharing the canonical 3DS user root (`Documents/Libretro/Saves/Azahar/Azahar`).
abstract final class AzaharMetalInternalService {
  static const String sessionExecutable = 'ios_azahar_metal_internal';

  static const String _prefBackend = 'n3ds_engine_backend_v1';
  static const String _prefScale = 'n3ds_metal_resolution_scale_v1';
  static const String _prefAsyncShaders = 'n3ds_metal_async_shaders_v1';
  static const String _prefMemoryless = 'n3ds_metal_memoryless_depth_v1';
  static const String _prefBicubic = 'n3ds_metal_bicubic_present_v1';
  static const String _prefNew3ds = 'n3ds_metal_is_new_3ds_v1';
  static const String _prefLayout = 'n3ds_metal_layout_mode_v1';
  static const String _prefSwap = 'n3ds_metal_swap_screens_v1';
  static const String _prefHud = 'n3ds_metal_show_hud_v1';

  static const int _jitArenaBytes = 128 * 1024 * 1024;
  static final _log = LoggerService.instance;

  static Stream<Map<String, dynamic>> get sessionEvents =>
      AzaharMetalInternalBridge.sessionEvents;

  static bool isNintendo3dsSystem(SystemModel system) {
    final folder = system.folderName.trim().toLowerCase();
    final name = system.realName.trim().toLowerCase();
    return folder == 'n3ds' ||
        folder == '3ds' ||
        folder == 'nintendo 3ds' ||
        name == 'nintendo 3ds' ||
        name == '3ds';
  }

  static Future<AzaharMetalAvailability> availability() =>
      AzaharMetalInternalBridge.availability();

  static Future<AzaharMetalSettings> loadSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final rawBackend = prefs.getString(_prefBackend);
      final backend = rawBackend == 'libretro'
          ? N3dsEngineBackend.libretro
          : N3dsEngineBackend.metalNative;
      final rawScale = prefs.getInt(_prefScale) ?? AzaharMetalSettings.defaults.resolutionScale;
      return AzaharMetalSettings(
        backend: backend,
        resolutionScale: rawScale.clamp(1, 10),
        asyncShaders: prefs.getBool(_prefAsyncShaders) ?? true,
        memorylessDepth: prefs.getBool(_prefMemoryless) ?? true,
        bicubicPresent: prefs.getBool(_prefBicubic) ?? false,
        isNew3ds: prefs.getBool(_prefNew3ds) ?? true,
        layoutMode: (prefs.getInt(_prefLayout) ?? 0).clamp(0, 4),
        swapScreens: prefs.getBool(_prefSwap) ?? false,
        showHud: prefs.getBool(_prefHud) ?? true,
      );
    } catch (_) {
      return AzaharMetalSettings.defaults;
    }
  }

  static Future<void> setBackend(N3dsEngineBackend backend) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefBackend,
      backend == N3dsEngineBackend.libretro ? 'libretro' : 'metal',
    );
  }

  static Future<void> setResolutionScale(int scale) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_prefScale, scale.clamp(1, 10));
  }

  static Future<void> setAsyncShaders(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefAsyncShaders, value);
  }

  static Future<void> setMemorylessDepth(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefMemoryless, value);
  }

  static Future<void> setBicubicPresent(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefBicubic, value);
  }

  static Future<void> setShowHud(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefHud, value);
  }

  /// True when the native Metal 3DS engine is selected by the user AND
  /// `AzaharMetalCore.framework` is actually bundled on this iOS build.
  static Future<bool> shouldLaunchMetalNative(SystemModel system) async {
    if (!Platform.isIOS || !isNintendo3dsSystem(system)) return false;
    final settings = await loadSettings();
    if (settings.backend != N3dsEngineBackend.metalNative) return false;
    final probe = await availability();
    return probe.available;
  }

  /// Canonical shared 3DS user root (`Documents/Libretro/Saves/Azahar/Azahar`)
  /// so saves, SDMC, NAND, sysdata, keys, cheats, and custom textures stay
  /// seamlessly shared between Azahar Metal native and Azahar Libretro.
  static Future<Directory> sharedUserDirectory() async {
    final saves = await LibretroInternalService.savesDirectory();
    final dir = Directory(p.join(saves.path, 'Azahar', 'Azahar'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static Future<Directory> cacheDirectory() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, 'AzaharMetal'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static Future<Directory> statesDirectory() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'Libretro', 'States', 'Azahar'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static Future<File> liveDebugLogFile() async {
    // Write to RewindBox's canonical Nintendo 3DS LiveDebug session log so the
    // existing Azahar LiveDebug capture profile receives [rb-metal] boot, JIT,
    // GPU error, and [rb-metal-perf] windows without requiring a new collector.
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(
      p.join(docs.path, 'Diagnostics', 'Nintendo3DS', 'Libretro'),
    );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return File(p.join(dir.path, 'session.log'));
  }

  static int _languageCodeFromLocale(Locale locale) {
    final key = Libretro3dsLanguage.forAppLocale(locale).toLowerCase();
    switch (key) {
      case 'japanese':
        return 0;
      case 'english':
        return 1;
      case 'french':
        return 2;
      case 'german':
        return 3;
      case 'italian':
        return 4;
      case 'spanish':
        return 5;
      case 'simplified chinese':
        return 6;
      case 'korean':
        return 7;
      case 'dutch':
        return 8;
      case 'portuguese':
        return 9;
      case 'russian':
        return 10;
      case 'traditional chinese':
        return 11;
      default:
        return 1;
    }
  }

  static Future<bool> _tryPrepareJit() async {
    if (!Platform.isIOS) return false;
    try {
      await LocalDevVpnRouteService.ensureReachable();
    } catch (e) {
      _log.i('[AzaharMetal] LocalDevVPN unavailable ($e); launching in FastInterp + GPU Metal mode.');
      return false;
    }
    if (!await PairingFileService.hasStoredPairingFile()) {
      _log.i('[AzaharMetal] No stored pairing file; launching in FastInterp + GPU Metal mode.');
      return false;
    }
    try {
      final pairing = await PairingFileService.storedFile();
      final facts = await AzaharMetalInternalBridge.prepareJit(
        pairingFilePath: pairing.path,
        bytes: _jitArenaBytes,
      );
      final ok = facts['success'] == true;
      _log.i(
        '[AzaharMetal] JIT prepare: success=$ok mode=${facts['mode']} '
        'code=${facts['code'] ?? ''} capacity=${facts['capacity']}',
      );
      return ok;
    } catch (e) {
      _log.w('[AzaharMetal] JIT prepare exception ($e); continuing in FastInterp mode.');
      return false;
    }
  }

  static Future<AzaharMetalLaunchOutcome> launch({
    required SystemModel system,
    required GameModel game,
    required Locale locale,
  }) async {
    final romPath = (game.romPath ?? '').trim();
    if (romPath.isEmpty || !await File(romPath).exists()) {
      return AzaharMetalLaunchOutcome.failure(
        errorCode: 'ROM_MISSING',
        errorMessage: 'Fichier de jeu 3DS introuvable.',
        technicalDetails: romPath,
      );
    }

    final settings = await loadSettings();
    final userDir = await sharedUserDirectory();
    final cacheDir = await cacheDirectory();
    final statesDir = await statesDirectory();
    final logFile = await liveDebugLogFile();

    final jitPrepared = await _tryPrepareJit();
    try {
      final res = await AzaharMetalInternalBridge.launch(<String, Object?>{
        'romPath': p.normalize(romPath),
        'userDir': userDir.path,
        'cacheDir': cacheDir.path,
        'statesDir': statesDir.path,
        'logPath': logFile.path,
        'resolutionScale': settings.resolutionScale,
        'layoutMode': settings.layoutMode,
        'swapScreens': settings.swapScreens,
        'isNew3ds': settings.isNew3ds,
        'asyncShaders': settings.asyncShaders,
        'memorylessDepth': settings.memorylessDepth,
        'bicubicPresent': settings.bicubicPresent,
        'frameLimitPct': 100,
        'language': _languageCodeFromLocale(locale),
        'showHud': settings.showHud,
      });

      if (res['success'] == true) {
        final jitActive = res['jitActive'] == true;
        final scale = (res['resolutionScale'] as num?)?.toInt() ?? settings.resolutionScale;
        final ver = res['coreVersion']?.toString() ?? 'Azahar-Metal';
        _log.i('[AzaharMetal] Session running: $ver scale=${scale}x jit=$jitActive');
        return AzaharMetalLaunchOutcome.ok(
          jitActive: jitActive,
          resolutionScale: scale,
          coreVersion: ver,
        );
      }

      if (jitPrepared) {
        await AzaharMetalInternalBridge.releaseJit();
      }
      final code = res['code']?.toString() ?? 'LAUNCH_FAILED';
      final msg = res['message']?.toString() ?? 'Échec du démarrage Azahar Metal.';
      _log.e('[AzaharMetal] Launch failed ($code): $msg');
      return AzaharMetalLaunchOutcome.failure(
        errorCode: code,
        errorMessage: msg,
        technicalDetails: 'AzaharMetal ($code): $msg',
      );
    } catch (e) {
      if (jitPrepared) {
        await AzaharMetalInternalBridge.releaseJit();
      }
      _log.e('[AzaharMetal] Launch exception: $e');
      return AzaharMetalLaunchOutcome.failure(
        errorCode: 'EXCEPTION',
        errorMessage: 'Erreur inattendue lors du lancement Azahar Metal.',
        technicalDetails: e.toString(),
      );
    }
  }
}
