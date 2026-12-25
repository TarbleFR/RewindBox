import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:azahar_metal_internal_bridge/azahar_metal_internal_bridge.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/texture_catalog_locale.dart';
import '../models/game_model.dart';
import '../models/system_model.dart';
import 'enhancements/adapters/azahar_enhancement_adapter.dart';
import 'enhancements/enhancement_adapter.dart';
import 'enhancements/enhancement_models.dart';
import 'enhancements/enhancement_service.dart';
import 'libretro_3ds_language.dart';
import 'libretro_core_option_store.dart';
import 'libretro_internal_service.dart';
import 'local_dev_vpn_route_service.dart';
import 'logger_service.dart';
import 'pairing_file_service.dart';
import 'launch_prerequisites.dart';

/// Selected Nintendo 3DS emulation engine during Metal-native validation coexistence.
enum N3dsEngineBackend {
  /// New standalone Apple Metal 3.0 native engine (`AzaharMetalCore.framework`).
  metalNative,

  /// Existing Libretro Azahar core (`azahar_libretro`).
  libretro,
}

/// Persisted user configuration for the standalone Apple Metal 3DS engine.
/// Shares canonical Nintendo 3DS system/CPU/fidelity options (`citra_*`) with
/// `Documents/Libretro/Config/Azahar.json` so migrating from Azahar Libretro
/// preserves console model, resolution, language, region, JIT, and shader precision.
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
    this.shadersAccurateMul = true,
    this.useCpuJit = true,
    this.useShaderJit = true,
    this.useFastInterp = true,
    this.customTextures = true,
    this.regionValue = -1,
    this.languageValue,
    this.cpuClockPct = 100,
    this.metalfxSpatial = true,
    this.frameInterpMode = 0,
    this.frameInterpTargetHz = 120,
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
  final bool shadersAccurateMul;
  final bool useCpuJit;
  final bool useShaderJit;
  final bool useFastInterp;
  final bool customTextures;
  final int regionValue;
  final String? languageValue;
  final int cpuClockPct;
  final bool metalfxSpatial;
  final int frameInterpMode;
  final int frameInterpTargetHz;

  static const AzaharMetalSettings defaults = AzaharMetalSettings(
    backend: N3dsEngineBackend.metalNative,
    resolutionScale: 10,
    asyncShaders: true,
    memorylessDepth: true,
    bicubicPresent: false,
    isNew3ds: false,
    layoutMode: 0,
    swapScreens: false,
    showHud: true,
    shadersAccurateMul: true,
    useCpuJit: true,
    useShaderJit: true,
    useFastInterp: true,
    customTextures: true,
    regionValue: -1,
    languageValue: null,
    cpuClockPct: 100,
    metalfxSpatial: true,
    frameInterpMode: 0,
    frameInterpTargetHz: 120,
  );
}

class AzaharMetalLaunchOutcome {
  const AzaharMetalLaunchOutcome.ok({
    required this.jitActive,
    required this.resolutionScale,
    required this.coreVersion,
    this.cpuMode = '',
    this.shaderJitActive = false,
    this.jitPairingExpired = false,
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
       coreVersion = '',
       cpuMode = '',
       shaderJitActive = false,
       jitPairingExpired = false;

  final bool success;
  final bool jitActive;
  final int resolutionScale;
  final String coreVersion;
  final String cpuMode;
  final bool shaderJitActive;
  final bool jitPairingExpired;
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
  static const String _prefAccurateMul = 'n3ds_metal_shaders_accurate_mul_v1';
  static const String _prefMetalFxSpatial = 'n3ds_metal_metalfx_spatial_v1';
  static const String _prefFiMode = 'n3ds_metal_fi_mode_v1';
  static const String _prefFiTargetHz = 'n3ds_metal_fi_target_hz_v1';

  static const int _jitArenaBytes = 128 * 1024 * 1024;
  static final _log = LoggerService.instance;
  static StreamSubscription<Map<String, dynamic>>? _settingsSubscription;
  static bool _nativeCallHandlerRegistered = false;
  static GameModel? _activeGame;

  static void _ensureSettingsPersistenceListener() {
    if (!Platform.isIOS) return;
    if (!_nativeCallHandlerRegistered) {
      _nativeCallHandlerRegistered = true;
      AzaharMetalInternalBridge.setNativeCallHandler(_handleNativeCall);
    }
    if (_settingsSubscription != null) return;
    _settingsSubscription = AzaharMetalInternalBridge.sessionEvents.listen((event) {
      final kind = event['event'];
      if (kind == 'settingsChanged') {
        unawaited(_persistNativeSettingsEvent(event));
      } else if (kind == 'ended') {
        _activeGame = null;
      }
    });
  }

  static GameModel _gameForNativeRequest(Map<String, dynamic> args) {
    final romPath = args['romPath']?.toString().trim() ?? '';
    final active = _activeGame;
    if (active != null && (romPath.isEmpty || active.romPath == romPath)) {
      return active;
    }
    final title = args['gameTitle']?.toString().trim() ?? '';
    final romname = romPath.isNotEmpty ? p.basename(romPath) : (title.isNotEmpty ? title : '3ds');
    final display = title.isNotEmpty ? title : p.basenameWithoutExtension(romname);
    return GameModel(
      romname: romname,
      realname: display,
      name: display,
      year: '',
      developer: '',
      publisher: '',
      genre: '',
      players: '',
      rating: 0.0,
      romPath: romPath.isNotEmpty ? romPath : null,
      systemFolderName: '3ds',
      titleName: display,
    );
  }

  static Future<Map<String, Object?>> _serializeEnhancementView(
    EnhancementGameView view,
  ) async {
    final service = EnhancementService.instance;
    final titleId = view.identity.key;
    var userFilePresent = false;
    final linesById = <String, List<String>>{};

    if (view.identity.known) {
      try {
        final userDir = await sharedUserDirectory();
        final file = File(p.join(userDir.path, 'cheats', '$titleId.txt'));
        final digest = await EnhancementFiles.digestOf(file);
        if (digest != null) {
          final stored = await service.store.game(view.identity.storeKey);
          final expected = stored?.files[p.join('cheats', '$titleId.txt')];
          if (expected == null || expected != digest) {
            userFilePresent = true;
          }
        }
      } catch (_) {}

      if (view.downloaded) {
        try {
          final record = await service.catalog.record(
            EnhancementEngine.azahar,
            titleId,
            download: false,
          );
          if (record != null) {
            for (final rawEntry in (record['entries'] as List? ?? const [])) {
              if (rawEntry is! Map) continue;
              final entry = Map<String, dynamic>.from(rawEntry);
              final id = entry['id']?.toString() ?? '';
              final lines = AzaharEnhancementAdapter.codeLines(entry);
              if (id.isNotEmpty && lines != null && lines.isNotEmpty) {
                linesById[id] = lines;
              }
            }
          }
        } catch (_) {}
      }
    }

    return <String, Object?>{
      'success': true,
      'titleId': titleId,
      'known': view.identity.known,
      'problem': view.identity.problem.name,
      'downloaded': view.downloaded,
      'installed': view.installed,
      'activeCount': view.activeCount,
      'userFilePresent': userFilePresent,
      'credits': view.credits,
      'items': <Map<String, Object?>>[
        for (final item in view.items)
          <String, Object?>{
            'id': item.id,
            'name': item.name,
            'category': item.category.name,
            'active': item.status == EnhancementStatus.active,
            'canActivate': item.canActivate,
            'problem': item.problem.name,
            'description': item.description,
            'version': item.version,
            'compatibility': item.compatibility,
            'exclusiveGroup': item.exclusiveGroup,
            if (item.payload['combo'] is List) 'combo': item.payload['combo'],
            if (item.payload['flags'] is List) 'flags': item.payload['flags'],
            'lines': linesById[item.id] ?? const <String>[],
          },
      ],
    };
  }

  static Future<dynamic> _handleNativeCall(
    String method,
    Map<String, dynamic> args,
  ) async {
    try {
      final service = EnhancementService.instance;
      if (method == 'cheatsLoad') {
        final game = _gameForNativeRequest(args);
        final download = args['download'] != false;
        final view = await service.open(game, '3ds', download: download);
        return await _serializeEnhancementView(view);
      }
      if (method == 'cheatsToggle') {
        final game = _gameForNativeRequest(args);
        final itemId = args['itemId']?.toString() ?? '';
        final enabled = args['enabled'] == true;
        if (itemId.isEmpty) {
          return <String, Object?>{
            'success': false,
            'code': 'INVALID_ARGUMENT',
            'message': 'Identifiant de code manquant.',
          };
        }
        final view = await service.open(game, '3ds', download: true);
        EnhancementItem? target;
        for (final item in view.items) {
          if (item.id == itemId) {
            target = item;
            break;
          }
        }
        if (target == null) {
          return <String, Object?>{
            'success': false,
            'code': 'NOT_FOUND',
            'message': 'Code introuvable dans le catalogue.',
          };
        }
        final updated = await service.setActive(game, '3ds', view, target, enabled);
        return await _serializeEnhancementView(updated);
      }
      if (method == 'cheatsDisableAll') {
        final game = _gameForNativeRequest(args);
        final view = await service.open(game, '3ds', download: true);
        if (view.identity.known && (view.installed || view.activeCount > 0)) {
          await service.restore(view.identity.storeKey);
        }
        final refreshed = await service.open(game, '3ds', download: true);
        return await _serializeEnhancementView(refreshed);
      }
      return <String, Object?>{
        'success': false,
        'code': 'UNIMPLEMENTED',
        'message': 'Méthode inconnue: $method',
      };
    } on EnhancementException catch (e) {
      return <String, Object?>{
        'success': false,
        'code': e.code,
        'message': e.detail ?? e.code,
      };
    } catch (e) {
      _log.w('[AzaharMetal] Native call $method failed: $e');
      return <String, Object?>{
        'success': false,
        'code': 'ERROR',
        'message': e.toString(),
      };
    }
  }

  static Future<bool?> _readPerGameCustomTexturesOverride(String gameKey) async {
    try {
      final configDir = await LibretroInternalService.configDirectory();
      final file = File(p.join(configDir.path, 'Games', 'Azahar.json'));
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final games = decoded['games'];
      if (games is! Map) return null;
      Object? entry = games[gameKey];
      if (entry is! Map && gameKey.startsWith('3ds/')) {
        entry = games['n3ds/${gameKey.substring(4)}'];
      }
      if (entry is! Map) return null;
      final raw = entry['citra_custom_textures']?.toString();
      if (raw == null || raw.trim().isEmpty) return null;
      return _parseEnabled(raw, fallback: true);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _persistNativeSettingsEvent(
    Map<String, dynamic> event,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final showHud = event['showHud'];
      if (showHud is bool) {
        await prefs.setBool(_prefHud, showHud);
      }
      final resolutionScale = event['resolutionScale'];
      if (resolutionScale is num) {
        await prefs.setInt(_prefScale, resolutionScale.toInt().clamp(1, 10));
      }
      final layoutMode = event['layoutMode'];
      if (layoutMode is num) {
        await prefs.setInt(_prefLayout, layoutMode.toInt().clamp(0, 4));
      }
      final swapScreens = event['swapScreens'];
      if (swapScreens is bool) {
        await prefs.setBool(_prefSwap, swapScreens);
      }
      final metalfxSpatial = event['metalfxSpatial'];
      if (metalfxSpatial is bool) {
        await prefs.setBool(_prefMetalFxSpatial, metalfxSpatial);
      }
      final fiMode = event['frameInterpMode'];
      if (fiMode is num) {
        await prefs.setInt(_prefFiMode, fiMode.toInt() != 0 ? 1 : 0);
      }
      final fiTargetHz = event['frameInterpTargetHz'];
      if (fiTargetHz is num) {
        await prefs.setInt(_prefFiTargetHz, fiTargetHz.toInt() >= 100 ? 120 : 60);
      }
    } catch (e) {
      _log.w('[AzaharMetal] Failed to persist live in-game settings update: $e');
    }
  }

  static bool _parseEnabled(String? raw, {required bool fallback}) {
    if (raw == null) return fallback;
    final v = raw.trim().toLowerCase();
    if (v == 'enabled' || v == 'true' || v == '1' || v == 'on') return true;
    if (v == 'disabled' || v == 'false' || v == '0' || v == 'off') return false;
    return fallback;
  }

  static int _parseRegionValue(String? raw) {
    if (raw == null) return -1;
    switch (raw.trim().toLowerCase()) {
      case 'japan':
        return 0;
      case 'usa':
        return 1;
      case 'europe':
        return 2;
      case 'australia':
        return 3;
      case 'china':
        return 4;
      case 'korea':
        return 5;
      case 'taiwan':
        return 6;
      case 'auto':
      default:
        return -1;
    }
  }

  static bool _parseIsNew3ds(String? raw, {required bool fallback}) {
    if (raw == null) return fallback;
    final v = raw.trim().toLowerCase();
    if (v == 'new 3ds' || v == 'enabled' || v == 'true' || v == '1') return true;
    if (v == 'old 3ds' || v == 'disabled' || v == 'false' || v == '0') return false;
    return fallback;
  }

  static int? _parseResolutionFactor(String? raw) {
    if (raw == null) return null;
    final match = RegExp(r'\d+').firstMatch(raw.trim());
    if (match == null) return null;
    final parsed = int.tryParse(match.group(0)!);
    if (parsed == null || parsed <= 0) return null;
    return parsed.clamp(1, 10);
  }

  static Future<Map<String, String>> _readLegacyAzaharOptions() async {
    try {
      return await LibretroCoreOptionStore().read(
        LibretroCoreOptionStore.azaharLibraryName,
      );
    } catch (_) {
      return const <String, String>{};
    }
  }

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
      final legacy = await _readLegacyAzaharOptions();
      final rawBackend = prefs.getString(_prefBackend);
      final backend = rawBackend == 'libretro'
          ? N3dsEngineBackend.libretro
          : N3dsEngineBackend.metalNative;

      // Preserve user's previously chosen Citra/Azahar resolution if no Metal-specific
      // scale was explicitly saved yet (default 10x otherwise, never silently lowered).
      final migratedScale = _parseResolutionFactor(legacy['citra_resolution_factor']);
      final rawScale =
          prefs.getInt(_prefScale) ??
          migratedScale ??
          AzaharMetalSettings.defaults.resolutionScale;

      // Console model strictly follows `citra_is_new_3ds` in Config/Azahar.json
      // (default Old 3DS = 2 cores, identical to citra_libretro when unset).
      final isNew3ds = _parseIsNew3ds(
        legacy['citra_is_new_3ds'],
        fallback: prefs.getBool(_prefNew3ds) ?? false,
      );

      // Preserve `citra_shaders_accurate_mul` (enabled by default in citra_libretro).
      final legacyAccurateMul = _parseEnabled(
        legacy['citra_shaders_accurate_mul'],
        fallback: true,
      );
      final shadersAccurateMul = prefs.getBool(_prefAccurateMul) ?? legacyAccurateMul;

      final legacyAsync = _parseEnabled(
        legacy['citra_async_shader_compilation'],
        fallback: true,
      );
      final asyncShaders = prefs.getBool(_prefAsyncShaders) ?? legacyAsync;

      final useCpuJit = _parseEnabled(legacy['citra_use_cpu_jit'], fallback: true);
      final useShaderJit = _parseEnabled(legacy['citra_use_shader_jit'], fallback: true);
      final useFastInterp = _parseEnabled(legacy['citra_use_fastinterp'], fallback: true);
      final customTextures = _parseEnabled(legacy['citra_custom_textures'], fallback: true);
      final regionValue = _parseRegionValue(legacy['citra_region_value']);
      final storedLang = legacy['citra_language_value']?.trim();
      final languageValue = (storedLang != null && storedLang.isNotEmpty) ? storedLang : null;
      final parsedClock = int.tryParse(legacy['citra_cpu_clock_percentage']?.trim() ?? '');
      final cpuClockPct = (parsedClock != null && parsedClock >= 5 && parsedClock <= 400)
          ? parsedClock
          : 100;

      return AzaharMetalSettings(
        backend: backend,
        resolutionScale: rawScale.clamp(1, 10),
        asyncShaders: asyncShaders,
        memorylessDepth: prefs.getBool(_prefMemoryless) ?? true,
        bicubicPresent: prefs.getBool(_prefBicubic) ?? false,
        isNew3ds: isNew3ds,
        layoutMode: (prefs.getInt(_prefLayout) ?? 0).clamp(0, 4),
        swapScreens: prefs.getBool(_prefSwap) ?? false,
        showHud: prefs.getBool(_prefHud) ?? true,
        shadersAccurateMul: shadersAccurateMul,
        useCpuJit: useCpuJit,
        useShaderJit: useShaderJit,
        useFastInterp: useFastInterp,
        customTextures: customTextures,
        regionValue: regionValue,
        languageValue: languageValue,
        cpuClockPct: cpuClockPct,
        metalfxSpatial: prefs.getBool(_prefMetalFxSpatial) ?? true,
        frameInterpMode: (prefs.getInt(_prefFiMode) ?? 0) != 0 ? 1 : 0,
        frameInterpTargetHz: (prefs.getInt(_prefFiTargetHz) ?? 120) >= 100 ? 120 : 60,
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

  static Future<void> setLayoutMode(int mode) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_prefLayout, mode.clamp(0, 4));
  }

  static Future<void> setSwapScreens(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefSwap, value);
  }

  static Future<void> setShadersAccurateMul(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefAccurateMul, value);
  }

  static Future<void> setMetalFxSpatial(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefMetalFxSpatial, value);
  }

  static Future<void> setFrameInterpMode(int mode) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_prefFiMode, mode != 0 ? 1 : 0);
  }

  static Future<void> setFrameInterpTargetHz(int hz) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_prefFiTargetHz, hz >= 100 ? 120 : 60);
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

  static int _languageCodeFromName(String name) {
    switch (name.trim().toLowerCase()) {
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

  static int _resolveLanguageCode(
    AzaharMetalSettings settings,
    Locale locale, {
    required bool hasNandConfig,
  }) {
    // Explicit `citra_language_value` in Config/Azahar.json always wins;
    // when a real 3DS NAND config already exists (e.g. imported French 3DS NAND)
    // and no explicit override was set, pass -1 so the core preserves NAND language.
    if (settings.languageValue != null) {
      return _languageCodeFromName(settings.languageValue!);
    }
    if (hasNandConfig) {
      return -1;
    }
    return _languageCodeFromName(Libretro3dsLanguage.forAppLocale(locale));
  }

  static Future<({bool ok, bool pairingExpired})> _tryPrepareJit() async {
    if (!Platform.isIOS) return (ok: false, pairingExpired: false);
    try {
      await LocalDevVpnRouteService.ensureReachable();
    } catch (e) {
      _log.i('[AzaharMetal] LocalDevVPN unavailable ($e); launching in FastInterp + GPU Metal mode.');
      return (ok: false, pairingExpired: false);
    }
    if (!await PairingFileService.hasStoredPairingFile()) {
      _log.i('[AzaharMetal] No stored pairing file; launching in FastInterp + GPU Metal mode.');
      return (ok: false, pairingExpired: false);
    }
    try {
      final pairing = await PairingFileService.storedFile();
      final facts = await AzaharMetalInternalBridge.prepareJit(
        pairingFilePath: pairing.path,
        bytes: _jitArenaBytes,
      );
      final ok = facts['success'] == true;
      final detail = '${facts['code'] ?? ''} ${facts['message'] ?? ''} ${facts['failure'] ?? ''}';
      _log.i(
        '[AzaharMetal] JIT prepare: success=$ok mode=${facts['mode']} '
        'code=${facts['code'] ?? ''} capacity=${facts['capacity']}',
      );
      final expired =
          !ok &&
          LaunchPrerequisites.classifyPostRouteFailure(detail) ==
              LaunchPrerequisite.pairingFileExpired;
      return (ok: ok, pairingExpired: expired);
    } catch (e) {
      _log.w('[AzaharMetal] JIT prepare exception ($e); continuing in FastInterp mode.');
      final expired =
          LaunchPrerequisites.classifyPostRouteFailure('$e') ==
              LaunchPrerequisite.pairingFileExpired;
      return (ok: false, pairingExpired: expired);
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
    _ensureSettingsPersistenceListener();
    _activeGame = game;
    final libretroSavesDir = await LibretroInternalService.savesDirectory();
    final libretroConfigDir = await LibretroInternalService.configDirectory();
    final skinsDir = await LibretroInternalService.skinsDirectory();
    final frontendDir = await LibretroInternalService.frontendDirectory();
    final userDir = await sharedUserDirectory();
    final cacheDir = await cacheDirectory();
    final statesDir = await statesDirectory();
    final logFile = await liveDebugLogFile();
    final gameKey = '3ds/${game.romname}';
    final perGameCustomTextures = await _readPerGameCustomTexturesOverride(gameKey);
    final effectiveCustomTextures = perGameCustomTextures ?? settings.customTextures;
    final uiLocale = TextureCatalogLocale.nativeLocale(locale);
    final nandConfigFile = File(
      p.join(
        userDir.path,
        'nand',
        'data',
        '00000000000000000000000000000000',
        'sysdata',
        '00010017',
        '00000000',
        'config',
      ),
    );
    final hasNandConfig = await nandConfigFile.exists();

    final jitResult = (settings.useCpuJit || settings.useShaderJit)
        ? await _tryPrepareJit()
        : (ok: false, pairingExpired: false);
    final jitPrepared = jitResult.ok;
    try {
      final res = await AzaharMetalInternalBridge.launch(<String, Object?>{
        'romPath': p.normalize(romPath),
        'gameTitle': game.name,
        'gameKey': gameKey,
        'userDir': userDir.path,
        'libretroSavesDir': libretroSavesDir.path,
        'libretroConfigDir': libretroConfigDir.path,
        'skinsDir': skinsDir.path,
        'frontendDir': frontendDir.path,
        'uiLocale': uiLocale,
        'cacheDir': cacheDir.path,
        'statesDir': statesDir.path,
        'logPath': logFile.path,
        'resolutionScale': settings.resolutionScale,
        'layoutMode': settings.layoutMode,
        'swapScreens': settings.swapScreens,
        'isNew3ds': settings.isNew3ds,
        'useCpuJit': settings.useCpuJit,
        'useShaderJit': settings.useShaderJit,
        'useFastInterp': settings.useFastInterp,
        'shadersAccurateMul': settings.shadersAccurateMul,
        'customTextures': effectiveCustomTextures,
        'regionValue': settings.regionValue,
        'cpuClockPct': settings.cpuClockPct,
        'asyncShaders': settings.asyncShaders,
        'memorylessDepth': settings.memorylessDepth,
        'bicubicPresent': settings.bicubicPresent,
        'frameLimitPct': 100,
        'language': _resolveLanguageCode(
          settings,
          locale,
          hasNandConfig: hasNandConfig,
        ),
        'showHud': settings.showHud,
        'metalfxSpatial': settings.metalfxSpatial,
        'frameInterpMode': settings.frameInterpMode,
        'frameInterpTargetHz': settings.frameInterpTargetHz,
      });

      if (res['success'] == true) {
        final jitActive = res['jitActive'] == true;
        final shaderJitActive = res['shaderJitActive'] == true;
        final cpuMode = res['cpuMode']?.toString() ?? (jitActive ? 'dynarmic' : 'fastinterp');
        final jitBlocks = (res['jitCpuBlocks'] as num?)?.toInt() ?? 0;
        final scale = (res['resolutionScale'] as num?)?.toInt() ?? settings.resolutionScale;
        final ver = res['coreVersion']?.toString() ?? 'Azahar-Metal';
        _log.i(
          '[AzaharMetal] Session running: $ver scale=${scale}x cpu=$cpuMode '
          'jit=$jitActive shaderJit=$shaderJitActive blocks=$jitBlocks '
          'model=${settings.isNew3ds ? 'N3DS' : 'O3DS'} '
          'accurateMul=${settings.shadersAccurateMul}',
        );
        return AzaharMetalLaunchOutcome.ok(
          jitActive: jitActive,
          resolutionScale: scale,
          coreVersion: ver,
          cpuMode: cpuMode,
          shaderJitActive: shaderJitActive,
          jitPairingExpired: jitResult.pairingExpired,
        );
      }

      _activeGame = null;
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
      _activeGame = null;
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
