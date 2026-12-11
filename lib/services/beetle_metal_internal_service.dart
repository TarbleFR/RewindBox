import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:beetle_metal_internal_bridge/beetle_metal_internal_bridge.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/game_model.dart';
import '../models/system_model.dart';
import 'diagnostics_directory.dart';
import 'libretro_internal_service.dart';
import 'local_dev_vpn_route_service.dart';
import 'logger_service.dart';
import 'pairing_file_service.dart';

/// PlayStation 1 emulation engine choice during Metal-native coexistence.
/// Never falls back silently between engines without explicit user choice.
enum Ps1EngineBackend {
  /// New standalone Apple Metal 3.0 native engine (`BeetleMetalCore.framework`).
  metalNative,

  /// Existing Libretro Beetle PSX HW core (Vulkan / MoltenVK).
  libretroVulkan,

  /// Existing Libretro Beetle PSX software core.
  libretroSoftware,
}

/// Complete persisted settings for RewindBox's Beetle Metal Native PlayStation engine.
class BeetleMetalSettings {
  const BeetleMetalSettings({
    this.backend = Ps1EngineBackend.metalNative,
    this.rendererMode = 0, // 0=Metal Native, 1=Software Reference (A/B)
    this.resolutionScaleX100 = 400, // 100,125,150,175,200,400,800,1600
    this.ditherMode = 0, // 0=Native 1x, 1=Internal, 2=Off
    this.deinterlaceMode = 0, // 0=Weave, 1=Bob
    this.cropOverscan = 2, // 0=Off, 1=Manual, 2=Smart
    this.aspectMode = 0, // 0=4:3 Auto .. 7=Integer
    this.widescreenHack = false,
    this.mdecYuvFilter = true,
    this.adaptiveSmoothing = false,
    this.memorylessDepth = true,
    this.pgxpMode = 1, // 0=Off, 1=Memory Only, 2=Memory+CPU
    this.pgxpVertexCache = false,
    this.pgxpPerspectiveTex = true,
    this.pgxpDepthBuffer = false,
    this.asyncPso = true,
    this.textureFilter = 0, // 0=Nearest,1=Bilinear,2=3-Point,3=SABR,4=xBR,5=xBRZ,6=JINC2
    this.postFilter = 0, // 0=None,1=FSR1,2=CAS,3=FXAA,4=Anime4K,5=CRT
    this.sharpness = 0.25,
    this.smaaPreset = 0, // 0=Off,1=Low,2=Medium,3=High,4=Ultra
    this.smaaPixelArtPreserve = true,
    this.smaaAdaptiveThreshold = true,
    this.smaaLinearSpace = false,
    this.smaaEdgeThreshold = 0.10,
    this.metalfxSpatial = false,
    this.frameInterpMode = 0, // 0=Off (default), 1=MetalFX FI (iOS 26), 2=VideoToolbox FI (iOS 26)
    this.frameInterpTargetHz = 60,
    this.hdrEnabled = false,
    this.hdrPeakNits = 1000.0,
    this.hdrPaperWhiteNits = 200.0,
    this.saturation = 1.0,
    this.brightness = 0.0,
    this.contrast = 1.0,
    this.vibrance = 0.0,
    this.exposure = 0.0,
    this.gamma = 1.0,
    this.colorTemperature = 0.0,
    this.bloomIntensity = 0.0,
    this.bloomRadius = 1.5,
    this.vignetteIntensity = 0.0,
    this.vignetteRadius = 0.75,
    this.shadowLift = 0.0,
    this.highlightRolloff = 0.0,
    this.hdTexturesEnabled = true,
    this.hdDumpEnabled = false,
    this.hdDumpPages = false,
    this.hdReplacePages = false,
    this.hdRamBudgetMb = 512,
    this.hdVramBudgetMb = 512,
    this.cpuOverclockPct = 100,
    this.cdSpeedup = 1,
    this.gteOverclock = false,
    this.skipBios = false,
    this.fastPal = false,
    this.enableMemcard1 = false,
    this.showHud = true,
  });

  final Ps1EngineBackend backend;
  final int rendererMode;
  final int resolutionScaleX100;
  final int ditherMode;
  final int deinterlaceMode;
  final int cropOverscan;
  final int aspectMode;
  final bool widescreenHack;
  final bool mdecYuvFilter;
  final bool adaptiveSmoothing;
  final bool memorylessDepth;
  final int pgxpMode;
  final bool pgxpVertexCache;
  final bool pgxpPerspectiveTex;
  final bool pgxpDepthBuffer;
  final bool asyncPso;
  final int textureFilter;
  final int postFilter;
  final double sharpness;
  final int smaaPreset;
  final bool smaaPixelArtPreserve;
  final bool smaaAdaptiveThreshold;
  final bool smaaLinearSpace;
  final double smaaEdgeThreshold;
  final bool metalfxSpatial;
  final int frameInterpMode;
  final int frameInterpTargetHz;
  final bool hdrEnabled;
  final double hdrPeakNits;
  final double hdrPaperWhiteNits;
  final double saturation;
  final double brightness;
  final double contrast;
  final double vibrance;
  final double exposure;
  final double gamma;
  final double colorTemperature;
  final double bloomIntensity;
  final double bloomRadius;
  final double vignetteIntensity;
  final double vignetteRadius;
  final double shadowLift;
  final double highlightRolloff;
  final bool hdTexturesEnabled;
  final bool hdDumpEnabled;
  final bool hdDumpPages;
  final bool hdReplacePages;
  final int hdRamBudgetMb;
  final int hdVramBudgetMb;
  final int cpuOverclockPct;
  final int cdSpeedup;
  final bool gteOverclock;
  final bool skipBios;
  final bool fastPal;
  final bool enableMemcard1;
  final bool showHud;

  static const BeetleMetalSettings defaults = BeetleMetalSettings();

  Map<String, Object?> toJson() => <String, Object?>{
    'backend': backend.name,
    'rendererMode': rendererMode,
    'resolutionScaleX100': resolutionScaleX100,
    'ditherMode': ditherMode,
    'deinterlaceMode': deinterlaceMode,
    'cropOverscan': cropOverscan,
    'aspectMode': aspectMode,
    'widescreenHack': widescreenHack,
    'mdecYuvFilter': mdecYuvFilter,
    'adaptiveSmoothing': adaptiveSmoothing,
    'memorylessDepth': memorylessDepth,
    'pgxpMode': pgxpMode,
    'pgxpVertexCache': pgxpVertexCache,
    'pgxpPerspectiveTex': pgxpPerspectiveTex,
    'pgxpDepthBuffer': pgxpDepthBuffer,
    'asyncPso': asyncPso,
    'textureFilter': textureFilter,
    'postFilter': postFilter,
    'sharpness': sharpness,
    'smaaPreset': smaaPreset,
    'smaaPixelArtPreserve': smaaPixelArtPreserve,
    'smaaAdaptiveThreshold': smaaAdaptiveThreshold,
    'smaaLinearSpace': smaaLinearSpace,
    'smaaEdgeThreshold': smaaEdgeThreshold,
    'metalfxSpatial': metalfxSpatial,
    'frameInterpMode': frameInterpMode,
    'frameInterpTargetHz': frameInterpTargetHz,
    'hdrEnabled': hdrEnabled,
    'hdrPeakNits': hdrPeakNits,
    'hdrPaperWhiteNits': hdrPaperWhiteNits,
    'saturation': saturation,
    'brightness': brightness,
    'contrast': contrast,
    'vibrance': vibrance,
    'exposure': exposure,
    'gamma': gamma,
    'colorTemperature': colorTemperature,
    'bloomIntensity': bloomIntensity,
    'bloomRadius': bloomRadius,
    'vignetteIntensity': vignetteIntensity,
    'vignetteRadius': vignetteRadius,
    'shadowLift': shadowLift,
    'highlightRolloff': highlightRolloff,
    'hdTexturesEnabled': hdTexturesEnabled,
    'hdDumpEnabled': hdDumpEnabled,
    'hdDumpPages': hdDumpPages,
    'hdReplacePages': hdReplacePages,
    'hdRamBudgetMb': hdRamBudgetMb,
    'hdVramBudgetMb': hdVramBudgetMb,
    'cpuOverclockPct': cpuOverclockPct,
    'cdSpeedup': cdSpeedup,
    'gteOverclock': gteOverclock,
    'skipBios': skipBios,
    'fastPal': fastPal,
    'enableMemcard1': enableMemcard1,
    'showHud': showHud,
  };

  factory BeetleMetalSettings.fromJson(Map<String, dynamic> j) {
    Ps1EngineBackend parseBackend(Object? v) {
      final s = v?.toString() ?? '';
      if (s == Ps1EngineBackend.libretroVulkan.name) return Ps1EngineBackend.libretroVulkan;
      if (s == Ps1EngineBackend.libretroSoftware.name) return Ps1EngineBackend.libretroSoftware;
      return Ps1EngineBackend.metalNative;
    }
    int i(String k, int d) => (j[k] as num?)?.toInt() ?? d;
    double f(String k, double d) => (j[k] as num?)?.toDouble() ?? d;
    bool b(String k, bool d) => (j[k] is bool) ? j[k] as bool : d;

    return BeetleMetalSettings(
      backend: parseBackend(j['backend']),
      rendererMode: i('rendererMode', 0).clamp(0, 1),
      resolutionScaleX100: i('resolutionScaleX100', 400).clamp(100, 1600),
      ditherMode: i('ditherMode', 0).clamp(0, 2),
      deinterlaceMode: i('deinterlaceMode', 0).clamp(0, 1),
      cropOverscan: i('cropOverscan', 2).clamp(0, 2),
      aspectMode: i('aspectMode', 0).clamp(0, 7),
      widescreenHack: b('widescreenHack', false),
      mdecYuvFilter: b('mdecYuvFilter', true),
      adaptiveSmoothing: b('adaptiveSmoothing', false),
      memorylessDepth: b('memorylessDepth', true),
      pgxpMode: i('pgxpMode', 1).clamp(0, 2),
      pgxpVertexCache: b('pgxpVertexCache', false),
      pgxpPerspectiveTex: b('pgxpPerspectiveTex', true),
      pgxpDepthBuffer: b('pgxpDepthBuffer', false),
      asyncPso: b('asyncPso', true),
      textureFilter: i('textureFilter', 0).clamp(0, 6),
      postFilter: i('postFilter', 0).clamp(0, 5),
      sharpness: f('sharpness', 0.25).clamp(0.0, 1.0),
      smaaPreset: i('smaaPreset', 0).clamp(0, 4),
      smaaPixelArtPreserve: b('smaaPixelArtPreserve', true),
      smaaAdaptiveThreshold: b('smaaAdaptiveThreshold', true),
      smaaLinearSpace: b('smaaLinearSpace', false),
      smaaEdgeThreshold: f('smaaEdgeThreshold', 0.10).clamp(0.03, 0.30),
      metalfxSpatial: b('metalfxSpatial', false),
      frameInterpMode: i('frameInterpMode', 0).clamp(0, 2),
      frameInterpTargetHz: i('frameInterpTargetHz', 60) >= 100 ? 120 : 60,
      hdrEnabled: b('hdrEnabled', false),
      hdrPeakNits: f('hdrPeakNits', 1000.0).clamp(200.0, 4000.0),
      hdrPaperWhiteNits: f('hdrPaperWhiteNits', 200.0).clamp(80.0, 600.0),
      saturation: f('saturation', 1.0).clamp(0.0, 2.0),
      brightness: f('brightness', 0.0).clamp(-0.5, 0.5),
      contrast: f('contrast', 1.0).clamp(0.5, 2.0),
      vibrance: f('vibrance', 0.0).clamp(-1.0, 1.0),
      exposure: f('exposure', 0.0).clamp(-2.0, 2.0),
      gamma: f('gamma', 1.0).clamp(0.5, 2.5),
      colorTemperature: f('colorTemperature', 0.0).clamp(-1.0, 1.0),
      bloomIntensity: f('bloomIntensity', 0.0).clamp(0.0, 1.0),
      bloomRadius: f('bloomRadius', 1.5).clamp(0.5, 4.0),
      vignetteIntensity: f('vignetteIntensity', 0.0).clamp(0.0, 1.0),
      vignetteRadius: f('vignetteRadius', 0.75).clamp(0.2, 1.2),
      shadowLift: f('shadowLift', 0.0).clamp(-0.25, 0.25),
      highlightRolloff: f('highlightRolloff', 0.0).clamp(0.0, 1.0),
      hdTexturesEnabled: b('hdTexturesEnabled', true),
      hdDumpEnabled: b('hdDumpEnabled', false),
      hdDumpPages: b('hdDumpPages', false),
      hdReplacePages: b('hdReplacePages', false),
      hdRamBudgetMb: i('hdRamBudgetMb', 512).clamp(64, 2048),
      hdVramBudgetMb: i('hdVramBudgetMb', 512).clamp(64, 2048),
      cpuOverclockPct: i('cpuOverclockPct', 100).clamp(100, 400),
      cdSpeedup: i('cdSpeedup', 1).clamp(1, 8),
      gteOverclock: b('gteOverclock', false),
      skipBios: b('skipBios', false),
      fastPal: b('fastPal', false),
      enableMemcard1: b('enableMemcard1', false),
      showHud: b('showHud', true),
    );
  }

  BeetleMetalSettings copyWith({
    Ps1EngineBackend? backend,
    int? rendererMode,
    int? resolutionScaleX100,
    int? ditherMode,
    int? deinterlaceMode,
    int? cropOverscan,
    int? aspectMode,
    bool? widescreenHack,
    bool? mdecYuvFilter,
    bool? adaptiveSmoothing,
    bool? memorylessDepth,
    int? pgxpMode,
    bool? pgxpVertexCache,
    bool? pgxpPerspectiveTex,
    bool? pgxpDepthBuffer,
    bool? asyncPso,
    int? textureFilter,
    int? postFilter,
    double? sharpness,
    int? smaaPreset,
    bool? smaaPixelArtPreserve,
    bool? smaaAdaptiveThreshold,
    bool? smaaLinearSpace,
    double? smaaEdgeThreshold,
    bool? metalfxSpatial,
    int? frameInterpMode,
    int? frameInterpTargetHz,
    bool? hdrEnabled,
    double? saturation,
    double? brightness,
    double? contrast,
    double? vibrance,
    double? exposure,
    double? gamma,
    double? colorTemperature,
    double? bloomIntensity,
    double? bloomRadius,
    double? vignetteIntensity,
    double? vignetteRadius,
    double? shadowLift,
    double? highlightRolloff,
    bool? hdTexturesEnabled,
    bool? hdDumpEnabled,
    int? cpuOverclockPct,
    int? cdSpeedup,
    bool? gteOverclock,
    bool? skipBios,
    bool? showHud,
  }) {
    return BeetleMetalSettings(
      backend: backend ?? this.backend,
      rendererMode: rendererMode ?? this.rendererMode,
      resolutionScaleX100: resolutionScaleX100 ?? this.resolutionScaleX100,
      ditherMode: ditherMode ?? this.ditherMode,
      deinterlaceMode: deinterlaceMode ?? this.deinterlaceMode,
      cropOverscan: cropOverscan ?? this.cropOverscan,
      aspectMode: aspectMode ?? this.aspectMode,
      widescreenHack: widescreenHack ?? this.widescreenHack,
      mdecYuvFilter: mdecYuvFilter ?? this.mdecYuvFilter,
      adaptiveSmoothing: adaptiveSmoothing ?? this.adaptiveSmoothing,
      memorylessDepth: memorylessDepth ?? this.memorylessDepth,
      pgxpMode: pgxpMode ?? this.pgxpMode,
      pgxpVertexCache: pgxpVertexCache ?? this.pgxpVertexCache,
      pgxpPerspectiveTex: pgxpPerspectiveTex ?? this.pgxpPerspectiveTex,
      pgxpDepthBuffer: pgxpDepthBuffer ?? this.pgxpDepthBuffer,
      asyncPso: asyncPso ?? this.asyncPso,
      textureFilter: textureFilter ?? this.textureFilter,
      postFilter: postFilter ?? this.postFilter,
      sharpness: sharpness ?? this.sharpness,
      smaaPreset: smaaPreset ?? this.smaaPreset,
      smaaPixelArtPreserve: smaaPixelArtPreserve ?? this.smaaPixelArtPreserve,
      smaaAdaptiveThreshold: smaaAdaptiveThreshold ?? this.smaaAdaptiveThreshold,
      smaaLinearSpace: smaaLinearSpace ?? this.smaaLinearSpace,
      smaaEdgeThreshold: smaaEdgeThreshold ?? this.smaaEdgeThreshold,
      metalfxSpatial: metalfxSpatial ?? this.metalfxSpatial,
      frameInterpMode: frameInterpMode ?? this.frameInterpMode,
      frameInterpTargetHz: frameInterpTargetHz ?? this.frameInterpTargetHz,
      hdrEnabled: hdrEnabled ?? this.hdrEnabled,
      hdrPeakNits: hdrPeakNits,
      hdrPaperWhiteNits: hdrPaperWhiteNits,
      saturation: saturation ?? this.saturation,
      brightness: brightness ?? this.brightness,
      contrast: contrast ?? this.contrast,
      vibrance: vibrance ?? this.vibrance,
      exposure: exposure ?? this.exposure,
      gamma: gamma ?? this.gamma,
      colorTemperature: colorTemperature ?? this.colorTemperature,
      bloomIntensity: bloomIntensity ?? this.bloomIntensity,
      bloomRadius: bloomRadius ?? this.bloomRadius,
      vignetteIntensity: vignetteIntensity ?? this.vignetteIntensity,
      vignetteRadius: vignetteRadius ?? this.vignetteRadius,
      shadowLift: shadowLift ?? this.shadowLift,
      highlightRolloff: highlightRolloff ?? this.highlightRolloff,
      hdTexturesEnabled: hdTexturesEnabled ?? this.hdTexturesEnabled,
      hdDumpEnabled: hdDumpEnabled ?? this.hdDumpEnabled,
      hdDumpPages: hdDumpPages,
      hdReplacePages: hdReplacePages,
      hdRamBudgetMb: hdRamBudgetMb,
      hdVramBudgetMb: hdVramBudgetMb,
      cpuOverclockPct: cpuOverclockPct ?? this.cpuOverclockPct,
      cdSpeedup: cdSpeedup ?? this.cdSpeedup,
      gteOverclock: gteOverclock ?? this.gteOverclock,
      skipBios: skipBios ?? this.skipBios,
      fastPal: fastPal,
      enableMemcard1: enableMemcard1,
      showHud: showHud ?? this.showHud,
    );
  }
}

class BeetleMetalLaunchOutcome {
  const BeetleMetalLaunchOutcome.ok({
    required this.jitActive,
    required this.resolutionScaleX100,
    required this.coreVersion,
  }) : success = true,
       errorCode = null,
       errorMessage = null,
       technicalDetails = null;

  const BeetleMetalLaunchOutcome.failure({
    required this.errorCode,
    required this.errorMessage,
    this.technicalDetails,
  }) : success = false,
       jitActive = false,
       resolutionScaleX100 = 100,
       coreVersion = '';

  final bool success;
  final bool jitActive;
  final int resolutionScaleX100;
  final String coreVersion;
  final String? errorCode;
  final String? errorMessage;
  final String? technicalDetails;
}

/// Manages RewindBox's standalone native Apple Metal PlayStation engine
/// (`BeetleMetalCore.framework`), coexisting safely with Libretro Beetle PSX HW/SW
/// and sharing canonical PS1 BIOS, memory cards, savestates, and HD texture packs.
abstract final class BeetleMetalInternalService {
  static const String sessionExecutable = 'ios_beetle_metal_internal';
  static const String _prefSettingsJson = 'ps1_beetle_metal_settings_v1';
  static const int _jitArenaBytes = 16 * 1024 * 1024;
  static final _log = LoggerService.instance;

  static Stream<Map<String, dynamic>> get sessionEvents =>
      BeetleMetalInternalBridge.sessionEvents;

  static bool isPlayStation1System(SystemModel system) {
    final folder = system.folderName.trim().toLowerCase();
    final name = system.realName.trim().toLowerCase();
    return folder == 'ps1' ||
        folder == 'psx' ||
        folder == 'playstation' ||
        name == 'playstation' ||
        name == 'playstation 1' ||
        name == 'ps1' ||
        name == 'psx';
  }

  static Future<BeetleMetalAvailability> availability() =>
      BeetleMetalInternalBridge.availability();

  static Future<BeetleMetalSettings> _seedFromExistingLibretroPs1Config() async {
    try {
      final cfgDir = await LibretroInternalService.configDirectory();
      final hwCfg = File(p.join(cfgDir.path, 'Beetle PSX HW.json'));
      if (!await hwCfg.exists()) return BeetleMetalSettings.defaults;
      final decoded = jsonDecode(await hwCfg.readAsString());
      final values = decoded is Map ? decoded['values'] : null;
      if (values is! Map) return BeetleMetalSettings.defaults;

      int scaleX100 = BeetleMetalSettings.defaults.resolutionScaleX100;
      final resRaw = values['beetle_psx_hw_internal_resolution']?.toString() ?? '';
      final match = RegExp(r'^(\d+)x').firstMatch(resRaw.trim());
      if (match != null) {
        final mult = int.tryParse(match.group(1)!) ?? 4;
        scaleX100 = (mult * 100).clamp(100, 1600);
      }

      int pgxpMode = BeetleMetalSettings.defaults.pgxpMode;
      final pgxpRaw = values['beetle_psx_hw_pgxp_mode']?.toString() ?? '';
      if (pgxpRaw == 'disabled') pgxpMode = 0;
      else if (pgxpRaw == 'memory only') pgxpMode = 1;
      else if (pgxpRaw == 'memory + CPU') pgxpMode = 2;

      bool enabledOpt(String key, bool fallback) {
        final v = values[key]?.toString();
        if (v == 'enabled') return true;
        if (v == 'disabled') return false;
        return fallback;
      }

      return BeetleMetalSettings.defaults.copyWith(
        resolutionScaleX100: scaleX100,
        pgxpMode: pgxpMode,
        pgxpVertexCache: enabledOpt('beetle_psx_hw_pgxp_vertex', BeetleMetalSettings.defaults.pgxpVertexCache),
        pgxpPerspectiveTex: enabledOpt('beetle_psx_hw_pgxp_texture', BeetleMetalSettings.defaults.pgxpPerspectiveTex),
        widescreenHack: enabledOpt('beetle_psx_hw_widescreen_hack', BeetleMetalSettings.defaults.widescreenHack),
        adaptiveSmoothing: enabledOpt('beetle_psx_hw_adaptive_smoothing', BeetleMetalSettings.defaults.adaptiveSmoothing),
        mdecYuvFilter: enabledOpt('beetle_psx_hw_mdec_yuv', BeetleMetalSettings.defaults.mdecYuvFilter),
        skipBios: enabledOpt('beetle_psx_hw_skip_bios', BeetleMetalSettings.defaults.skipBios),
        gteOverclock: enabledOpt('beetle_psx_hw_gte_overclock', BeetleMetalSettings.defaults.gteOverclock),
      );
    } catch (_) {
      return BeetleMetalSettings.defaults;
    }
  }

  static Future<BeetleMetalSettings> loadSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefSettingsJson);
      if (raw == null || raw.isEmpty) {
        return await _seedFromExistingLibretroPs1Config();
      }
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return BeetleMetalSettings.fromJson(decoded);
      }
      return await _seedFromExistingLibretroPs1Config();
    } catch (_) {
      return BeetleMetalSettings.defaults;
    }
  }

  static Future<void> saveSettings(BeetleMetalSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefSettingsJson, jsonEncode(settings.toJson()));
  }

  /// True when the user selected Beetle Metal Native AND `BeetleMetalCore.framework`
  /// is bundled on this iOS build. Does NOT silently override an explicit Libretro choice.
  static Future<bool> shouldLaunchMetalNative(SystemModel system) async {
    if (!Platform.isIOS || !isPlayStation1System(system)) return false;
    final settings = await loadSettings();
    if (settings.backend != Ps1EngineBackend.metalNative) return false;
    final probe = await availability();
    return probe.available;
  }

  static Future<Directory> cacheDirectory() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, 'BeetleMetal'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<Directory> modelsDirectory() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, 'BeetleMetal', 'CoreMLModels'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<Directory> statesDirectory() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'Libretro', 'States', 'Beetle PSX HW'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<File> liveDebugLogFile() async {
    final dir = await DiagnosticsDirectory.directory(system: 'PS1', service: 'Libretro');
    final session = File(p.join(dir.path, 'session.log'));
    final previous = File(p.join(dir.path, 'previous-session.log'));
    try {
      if (await session.exists()) {
        if (await previous.exists()) await previous.delete();
        await session.rename(previous.path);
      }
    } catch (_) {}
    return session;
  }

  static Future<bool> _tryPrepareJit() async {
    if (!Platform.isIOS) return false;
    try {
      await LocalDevVpnRouteService.ensureReachable();
    } catch (e) {
      _log.i('[BeetleMetal] LocalDevVPN unavailable ($e); launching in Interpreter + Metal 3.0 mode.');
      return false;
    }
    if (!await PairingFileService.hasStoredPairingFile()) {
      _log.i('[BeetleMetal] No stored pairing file; launching in Interpreter + Metal 3.0 mode.');
      return false;
    }
    try {
      final pairing = await PairingFileService.storedFile();
      final facts = await BeetleMetalInternalBridge.prepareJit(
        pairingFilePath: pairing.path,
        bytes: _jitArenaBytes,
      );
      final ok = facts['success'] == true;
      _log.i(
        '[BeetleMetal] Lightrec 16 MiB JIT prepare: success=$ok mode=${facts['mode']} '
        'code=${facts['code'] ?? ''} helper=${facts['helperConnected']} '
        'attached=${facts['pidAttached']} prepared=${facts['prepared']} '
        'probe=${facts['executableProbe']} nonce=${facts['nonceProbe']} '
        'detached=${facts['detached']} completed=${facts['helperCompleted']} '
        'released=${facts['debuggerReleased']} capacity=${facts['capacity']} '
        'ms=${facts['elapsedMs']} ${facts['failure'] ?? ''} ${facts['message'] ?? ''}',
      );
      return ok;
    } catch (e) {
      _log.w('[BeetleMetal] JIT prepare exception ($e); continuing in Interpreter mode.');
      return false;
    }
  }

  static Future<BeetleMetalLaunchOutcome> launch({
    required SystemModel system,
    required GameModel game,
    required Locale locale,
  }) async {
    final romPath = (game.romPath ?? '').trim();
    if (romPath.isEmpty || !await File(romPath).exists()) {
      return BeetleMetalLaunchOutcome.failure(
        errorCode: 'ROM_MISSING',
        errorMessage: 'Fichier de jeu PlayStation introuvable.',
        technicalDetails: romPath,
      );
    }

    final settings = await loadSettings();
    final sysDir = await LibretroInternalService.systemDirectory();
    final savesDir = await LibretroInternalService.savesDirectory();
    final statesDir = await statesDirectory();
    final cacheDir = await cacheDirectory();
    final logFile = await liveDebugLogFile();

    final jitPrepared = await _tryPrepareJit();
    try {
      final res = await BeetleMetalInternalBridge.launch(<String, Object?>{
        'romPath': p.normalize(romPath),
        'systemDir': sysDir.path,
        'savesDir': savesDir.path,
        'statesDir': statesDir.path,
        'cacheDir': cacheDir.path,
        'logPath': logFile.path,
        'enableJit': jitPrepared,
        'graphics': settings.toJson(),
      });

      if (res['success'] == true) {
        final jitActive = res['jitActive'] == true;
        final scale = (res['resolutionScaleX100'] as num?)?.toInt() ?? settings.resolutionScaleX100;
        final ver = res['coreVersion']?.toString() ?? 'BeetleMetalCore';
        _log.i('[BeetleMetal] Session running: $ver scale=${scale / 100.0}x jit=$jitActive');
        return BeetleMetalLaunchOutcome.ok(
          jitActive: jitActive,
          resolutionScaleX100: scale,
          coreVersion: ver,
        );
      }

      if (jitPrepared) {
        await BeetleMetalInternalBridge.releaseJit();
      }
      final code = res['code']?.toString() ?? 'LAUNCH_FAILED';
      final msg = res['message']?.toString() ?? 'Échec du démarrage Beetle PSX Metal.';
      _log.e('[BeetleMetal] Launch failed ($code): $msg');
      return BeetleMetalLaunchOutcome.failure(
        errorCode: code,
        errorMessage: msg,
        technicalDetails: 'BeetleMetal ($code): $msg',
      );
    } catch (e) {
      if (jitPrepared) {
        await BeetleMetalInternalBridge.releaseJit();
      }
      _log.e('[BeetleMetal] Launch exception: $e');
      return BeetleMetalLaunchOutcome.failure(
        errorCode: 'EXCEPTION',
        errorMessage: 'Erreur inattendue lors du lancement Beetle PSX Metal.',
        technicalDetails: e.toString(),
      );
    }
  }
}
