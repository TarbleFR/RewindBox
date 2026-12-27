import 'dart:async';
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
import 'launch_prerequisites.dart';
import 'retro_achievements_identity.dart';
import 'retro_achievements_session_service.dart';
import 'retroachievements_hash_service.dart';

/// PlayStation 1 emulation engine choice during Metal-native coexistence.
/// Never falls back silently between engines without explicit user choice.
enum Ps1EngineBackend {
  /// Standalone Apple Metal 4 native engine (`BeetleMetalCore.framework`, with Metal 3 fallback on iOS < 26).
  metalNative,

  /// Existing Libretro Beetle PSX HW core (Vulkan / MoltenVK).
  libretroVulkan,

  /// Existing Libretro Beetle PSX software core.
  libretroSoftware,
}

/// PS1 controller port modes (matches BeetleMetalCoreABI.h NeoPS1ControllerType).
abstract final class Ps1ControllerMode {
  static const int none = 0; // Aucun périphérique
  static const int digital = 1; // Manette PlayStation numérique (0x41)
  static const int dualShockAnalog = 2; // DualShock analogique (démarrage 0x73)
  static const int analogCompat = 3; // Contrôleur analogique compatible (DualAnalog 0x73)
  static const int negcon = 4; // neGcon (0x23)
  static const int auto = 5; // Automatique (base PS1 + DualShock démarrage 0x41)
  static const int dualShockDigital = 6; // DualShock avec démarrage numérique (0x41 -> 0x73)
  static const int analogJoystick = 7; // Analog Joystick (0x53)

  static const List<int> selectableModes = <int>[
    auto,
    digital,
    dualShockDigital,
    dualShockAnalog,
    analogCompat,
    none,
  ];

  static int sanitize(int mode) {
    if (mode == none ||
        mode == digital ||
        mode == dualShockAnalog ||
        mode == analogCompat ||
        mode == negcon ||
        mode == auto ||
        mode == dualShockDigital ||
        mode == analogJoystick) {
      return mode;
    }
    return auto;
  }
}

/// Right analog stick camera/mapping modes for PS1 games (matches BeetleMetalInternalBridgePlugin.mm).
abstract final class Ps1RightStickMode {
  static const int auto = 0; // Auto: Spyro/Tomb Raider/etc. & digital 0x41 -> L2/R2; Silent Hill/Armored Core -> L1/R1; GT/Ape Escape -> Native
  static const int l2R2 = 1; // Caméra L2 / R2 (Spyro, MediEvil, Tomb Raider, RPG…)
  static const int l2R2Inverted = 2; // Caméra L2 / R2 inversée
  static const int l1R1 = 3; // Caméra L1 / R1 (Silent Hill, Armored Core, Tenchu…)
  static const int l1R1Inverted = 4; // Caméra L1 / R1 inversée
  static const int fourAxis = 5; // 4 axes : L1/R1 (X) + L2/R2 (Y)
  static const int native = 6; // Natif (DualShock uniquement)

  static int sanitize(int mode) => (mode >= auto && mode <= native) ? mode : auto;
}

/// Complete persisted settings for RewindBox's Beetle Metal Native PlayStation engine.
class BeetleMetalSettings {
  const BeetleMetalSettings({
    this.backend = Ps1EngineBackend.metalNative,
    this.rendererMode = 0, // 0=Metal Native, 1=Software Reference (A/B)
    this.resolutionScaleX100 = 400, // 100,125,150,175,200,400,800,1600
    this.resolutionExplicit = false,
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
    this.frameInterpMode = 0, // 0=Off (default), 1=MetalFX FI (iOS 26+)
    this.frameInterpTargetHz = 120,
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
    this.port1ControllerMode = Ps1ControllerMode.auto,
    this.port2ControllerMode = Ps1ControllerMode.auto,
    this.leftStickToDpad = 0, // 0=Auto (digital games), 1=Forced (always), 2=Off
    this.rightStickCameraMode = Ps1RightStickMode.auto,
    this.rumbleEnabled = false, // Disabled by default (controller & phone haptics)
  });

  final Ps1EngineBackend backend;
  final int rendererMode;
  final int resolutionScaleX100;
  final bool resolutionExplicit;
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
  final int port1ControllerMode;
  final int port2ControllerMode;
  final int leftStickToDpad;
  final int rightStickCameraMode;
  final bool rumbleEnabled;

  static const BeetleMetalSettings defaults = BeetleMetalSettings();

  Map<String, Object?> toJson() => <String, Object?>{
    'backend': backend.name,
    'rendererMode': rendererMode,
    'resolutionScaleX100': resolutionScaleX100,
    'resolutionExplicit': resolutionExplicit,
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
    'port1ControllerMode': port1ControllerMode,
    'port2ControllerMode': port2ControllerMode,
    'leftStickToDpad': leftStickToDpad,
    'rightStickCameraMode': rightStickCameraMode,
    'rumbleEnabled': rumbleEnabled,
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
      resolutionExplicit: b('resolutionExplicit', false),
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
      frameInterpTargetHz: i('frameInterpTargetHz', 120) >= 100 ? 120 : 60,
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
      cdSpeedup: i('cdSpeedup', 1).clamp(1, 7),
      gteOverclock: b('gteOverclock', false),
      skipBios: b('skipBios', false),
      fastPal: b('fastPal', false),
      enableMemcard1: b('enableMemcard1', false),
      showHud: b('showHud', true),
      port1ControllerMode: Ps1ControllerMode.sanitize(
        i('port1ControllerMode', Ps1ControllerMode.auto),
      ),
      port2ControllerMode: Ps1ControllerMode.sanitize(
        i('port2ControllerMode', Ps1ControllerMode.auto),
      ),
      leftStickToDpad: i('leftStickToDpad', 0).clamp(0, 2),
      rightStickCameraMode: Ps1RightStickMode.sanitize(
        i('rightStickCameraMode', Ps1RightStickMode.auto),
      ),
      rumbleEnabled: b('rumbleEnabled', false),
    );
  }

  BeetleMetalSettings copyWith({
    Ps1EngineBackend? backend,
    int? rendererMode,
    int? resolutionScaleX100,
    bool? resolutionExplicit,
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
    int? port1ControllerMode,
    int? port2ControllerMode,
    int? leftStickToDpad,
    int? rightStickCameraMode,
    bool? rumbleEnabled,
  }) {
    return BeetleMetalSettings(
      backend: backend ?? this.backend,
      rendererMode: rendererMode ?? this.rendererMode,
      resolutionScaleX100: resolutionScaleX100 ?? this.resolutionScaleX100,
      resolutionExplicit: resolutionExplicit ?? this.resolutionExplicit,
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
      port1ControllerMode: port1ControllerMode ?? this.port1ControllerMode,
      port2ControllerMode: port2ControllerMode ?? this.port2ControllerMode,
      leftStickToDpad: leftStickToDpad ?? this.leftStickToDpad,
      rightStickCameraMode: rightStickCameraMode ?? this.rightStickCameraMode,
      rumbleEnabled: rumbleEnabled ?? this.rumbleEnabled,
    );
  }
}

class BeetleMetalLaunchOutcome {
  const BeetleMetalLaunchOutcome.ok({
    required this.jitActive,
    required this.resolutionScaleX100,
    required this.coreVersion,
    this.jitPairingExpired = false,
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
       coreVersion = '',
       jitPairingExpired = false;

  final bool success;
  final bool jitActive;
  final int resolutionScaleX100;
  final String coreVersion;
  final bool jitPairingExpired;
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
  static const String _prefGameControllersJson = 'ps1_beetle_metal_game_controllers_v1';
  static const int _jitArenaBytes = 16 * 1024 * 1024;
  static final _log = LoggerService.instance;
  static StreamSubscription<Map<String, dynamic>>? _livePersistSub;

  static void _ensureLiveConfigPersistence() {
    if (_livePersistSub != null || !Platform.isIOS) return;
    _livePersistSub = BeetleMetalInternalBridge.sessionEvents.listen((event) {
      final kind = event['event'];
      if (kind == 'graphicsConfigChanged') {
        unawaited(_persistLiveGraphicsUpdate(event));
      } else if (kind == 'controllerConfigChanged') {
        unawaited(_persistLiveControllerUpdate(event));
      }
    });
  }

  static Future<void> _persistLiveControllerUpdate(Map<String, dynamic> event) async {
    try {
      final gameKey = (event['gameKey']?.toString() ?? '').trim();
      final p1 = (event['port1ControllerMode'] as num?)?.toInt();
      final p2 = (event['port2ControllerMode'] as num?)?.toInt();
      final ls = (event['leftStickToDpad'] as num?)?.toInt();
      final rs = (event['rightStickCameraMode'] as num?)?.toInt();
      if (gameKey.isNotEmpty) {
        await setGameControllerOverride(
          gameKey: gameKey,
          port1Mode: p1 != null ? Ps1ControllerMode.sanitize(p1) : null,
          port2Mode: p2 != null ? Ps1ControllerMode.sanitize(p2) : null,
          leftStickToDpad: ls?.clamp(0, 2),
          rightStickCameraMode: rs != null ? Ps1RightStickMode.sanitize(rs) : null,
        );
      } else if (p1 != null || p2 != null || ls != null || rs != null) {
        final cur = await loadSettings();
        await saveSettings(cur.copyWith(
          port1ControllerMode: p1 != null ? Ps1ControllerMode.sanitize(p1) : cur.port1ControllerMode,
          port2ControllerMode: p2 != null ? Ps1ControllerMode.sanitize(p2) : cur.port2ControllerMode,
          leftStickToDpad: ls?.clamp(0, 2) ?? cur.leftStickToDpad,
          rightStickCameraMode: rs != null ? Ps1RightStickMode.sanitize(rs) : cur.rightStickCameraMode,
        ));
      }
    } catch (e) {
      _log.w('[BeetleMetal] Failed to persist live pause-menu controller update: $e');
    }
  }

  static Future<Map<String, Map<String, int>>> loadAllGameControllerOverrides() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefGameControllersJson);
      if (raw == null || raw.isEmpty) return <String, Map<String, int>>{};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, Map<String, int>>{};
      final out = <String, Map<String, int>>{};
      for (final entry in decoded.entries) {
        if (entry.value is! Map) continue;
        final m = entry.value as Map;
        final ports = <String, int>{};
        final p1 = (m['p1'] as num?)?.toInt();
        final p2 = (m['p2'] as num?)?.toInt();
        final ls = (m['ls'] as num?)?.toInt();
        final rs = (m['rs'] as num?)?.toInt();
        if (p1 != null) ports['p1'] = Ps1ControllerMode.sanitize(p1);
        if (p2 != null) ports['p2'] = Ps1ControllerMode.sanitize(p2);
        if (ls != null) ports['ls'] = ls.clamp(0, 2);
        if (rs != null) ports['rs'] = Ps1RightStickMode.sanitize(rs);
        if (ports.isNotEmpty) out[entry.key.toString()] = ports;
      }
      return out;
    } catch (_) {
      return <String, Map<String, int>>{};
    }
  }

  static Future<void> setGameControllerOverride({
    required String gameKey,
    int? port1Mode,
    int? port2Mode,
    int? leftStickToDpad,
    int? rightStickCameraMode,
  }) async {
    final key = gameKey.trim();
    if (key.isEmpty) return;
    final all = await loadAllGameControllerOverrides();
    final cur = Map<String, int>.from(all[key] ?? const <String, int>{});
    if (port1Mode != null) cur['p1'] = Ps1ControllerMode.sanitize(port1Mode);
    if (port2Mode != null) cur['p2'] = Ps1ControllerMode.sanitize(port2Mode);
    if (leftStickToDpad != null) cur['ls'] = leftStickToDpad.clamp(0, 2);
    if (rightStickCameraMode != null) cur['rs'] = Ps1RightStickMode.sanitize(rightStickCameraMode);
    if (cur.isEmpty) {
      all.remove(key);
    } else {
      all[key] = cur;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefGameControllersJson, jsonEncode(all));
  }

  static Future<void> clearGameControllerOverride(String gameKey) async {
    final all = await loadAllGameControllerOverrides();
    if (all.remove(gameKey.trim()) == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefGameControllersJson, jsonEncode(all));
  }

  static Future<void> _persistLiveGraphicsUpdate(Map<String, dynamic> event) async {
    try {
      final cur = await loadSettings();
      final nextScale = (event['resolutionScaleX100'] as num?)?.toInt();
      final resExplicit = event['resolutionExplicit'] == true ||
          (nextScale != null && nextScale != cur.resolutionScaleX100);
      final updated = cur.copyWith(
        resolutionScaleX100: nextScale?.clamp(100, 1600) ?? cur.resolutionScaleX100,
        resolutionExplicit: resExplicit ? true : cur.resolutionExplicit,
        aspectMode: (event['aspectMode'] as num?)?.toInt().clamp(0, 7) ?? cur.aspectMode,
        adaptiveSmoothing: (event['adaptiveSmoothing'] is bool)
            ? event['adaptiveSmoothing'] as bool
            : cur.adaptiveSmoothing,
        textureFilter: (event['textureFilter'] as num?)?.toInt().clamp(0, 6) ?? cur.textureFilter,
        postFilter: (event['postFilter'] as num?)?.toInt().clamp(0, 5) ?? cur.postFilter,
        smaaPreset: (event['smaaPreset'] as num?)?.toInt().clamp(0, 4) ?? cur.smaaPreset,
        metalfxSpatial: (event['metalfxSpatial'] is bool)
            ? event['metalfxSpatial'] as bool
            : cur.metalfxSpatial,
        frameInterpMode: (event['frameInterpMode'] as num?)?.toInt().clamp(0, 2) ?? cur.frameInterpMode,
        frameInterpTargetHz: (event['frameInterpTargetHz'] as num?) != null
            ? (((event['frameInterpTargetHz'] as num).toInt() >= 100) ? 120 : 60)
            : cur.frameInterpTargetHz,
        showHud: (event['showHud'] is bool) ? event['showHud'] as bool : cur.showHud,
        leftStickToDpad: (event['leftStickToDpad'] as num?)?.toInt().clamp(0, 2) ?? cur.leftStickToDpad,
        rumbleEnabled: (event['rumbleEnabled'] is bool)
            ? event['rumbleEnabled'] as bool
            : cur.rumbleEnabled,
      );
      await saveSettings(updated);
    } catch (e) {
      _log.w('[BeetleMetal] Failed to persist live pause-menu graphics update: $e');
    }
  }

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

  static Future<Map<String, String>> _readLibretroPs1Values({String? gameKey}) async {
    final merged = <String, String>{};
    try {
      final cfgDir = await LibretroInternalService.configDirectory();
      final hwCfg = File(p.join(cfgDir.path, 'Beetle PSX HW.json'));
      if (await hwCfg.exists()) {
        final decoded = jsonDecode(await hwCfg.readAsString());
        final values = decoded is Map ? decoded['values'] : null;
        if (values is Map) {
          for (final e in values.entries) {
            if (e.value is String) merged[e.key.toString()] = e.value as String;
          }
        }
      }
      if (gameKey != null && gameKey.isNotEmpty) {
        final gamesCfg = File(p.join(cfgDir.path, 'Games', 'Beetle PSX HW.json'));
        if (await gamesCfg.exists()) {
          final decoded = jsonDecode(await gamesCfg.readAsString());
          final games = decoded is Map ? decoded['games'] : null;
          final entry = games is Map ? games[gameKey] : null;
          if (entry is Map) {
            for (final e in entry.entries) {
              if (e.value is String) merged[e.key.toString()] = e.value as String;
            }
          }
        }
      }
    } catch (_) {}
    return merged;
  }

  static Future<Map<String, String>> _readPerGameLibretroPs1Values(String gameKey) async {
    final result = <String, String>{};
    if (gameKey.isEmpty) return result;
    try {
      final cfgDir = await LibretroInternalService.configDirectory();
      final gamesCfg = File(p.join(cfgDir.path, 'Games', 'Beetle PSX HW.json'));
      if (await gamesCfg.exists()) {
        final decoded = jsonDecode(await gamesCfg.readAsString());
        final games = decoded is Map ? decoded['games'] : null;
        final entry = games is Map ? games[gameKey] : null;
        if (entry is Map) {
          for (final e in entry.entries) {
            if (e.value is String) result[e.key.toString()] = e.value as String;
          }
        }
      }
    } catch (_) {}
    return result;
  }

  static int? _parseScaleFromLibretroOption(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final match = RegExp(r'^(\d+)x').firstMatch(raw.trim());
    if (match == null) return null;
    final mult = int.tryParse(match.group(1)!);
    if (mult == null) return null;
    return (mult * 100).clamp(100, 1600);
  }

  static BeetleMetalSettings _applyLibretroValues(
    BeetleMetalSettings base,
    Map<String, String> values, {
    required bool applyResolution,
    required bool applyAllOptions,
  }) {
    if (values.isEmpty) return base;
    int scaleX100 = base.resolutionScaleX100;
    if (applyResolution) {
      final parsed = _parseScaleFromLibretroOption(values['beetle_psx_hw_internal_resolution']);
      if (parsed != null) scaleX100 = parsed;
    }
    if (!applyAllOptions) {
      return scaleX100 == base.resolutionScaleX100 ? base : base.copyWith(resolutionScaleX100: scaleX100);
    }

    int pgxpMode = base.pgxpMode;
    final pgxpRaw = values['beetle_psx_hw_pgxp_mode'] ?? '';
    if (pgxpRaw == 'disabled') pgxpMode = 0;
    else if (pgxpRaw == 'memory only') pgxpMode = 1;
    else if (pgxpRaw == 'memory + CPU') pgxpMode = 2;

    bool enabledOpt(String key, bool fallback) {
      final v = values[key];
      if (v == 'enabled') return true;
      if (v == 'disabled') return false;
      return fallback;
    }

    int cpuOc = base.cpuOverclockPct;
    final ocRaw = values['beetle_psx_hw_cpu_freq_scale'] ?? '';
    final ocMatch = RegExp(r'^(\d+)%').firstMatch(ocRaw.trim());
    if (ocMatch != null) {
      cpuOc = (int.tryParse(ocMatch.group(1)!) ?? cpuOc).clamp(100, 400);
    }

    int cdSpeed = base.cdSpeedup;
    final cdRaw = values['beetle_psx_hw_cd_fastload'] ?? '';
    final cdMatch = RegExp(r'^(\d+)x').firstMatch(cdRaw.trim());
    if (cdMatch != null) {
      // Libretro encodes CD speed as 2x(native), 4x, 6x, ..., 14x (2x native = 1x multiplier).
      final parsed = int.tryParse(cdMatch.group(1)!);
      if (parsed != null && parsed >= 2) {
        cdSpeed = (parsed ~/ 2).clamp(1, 7);
      }
    }

    bool hdTextures = base.hdTexturesEnabled;
    final replaceTex = values['beetle_psx_hw_replace_textures'];
    final trackTex = values['beetle_psx_hw_track_textures'];
    if (replaceTex != null || trackTex != null) {
      if (replaceTex == 'disabled' || trackTex == 'disabled') {
        hdTextures = false;
      } else if (replaceTex == 'enabled' && (trackTex == null || trackTex == 'enabled')) {
        hdTextures = true;
      }
    }
    final hdDump = enabledOpt('beetle_psx_hw_dump_textures', base.hdDumpEnabled);

    final widescreen = enabledOpt('beetle_psx_hw_widescreen_hack', base.widescreenHack);
    int aspectMode = base.aspectMode;
    final wsAspect = values['beetle_psx_hw_widescreen_hack_aspect_ratio'];
    if (widescreen && aspectMode == 0 && wsAspect != null) {
      aspectMode = switch (wsAspect) {
        '16:9' => 1,
        '16:10' => 2,
        '19.5:9' => 3,
        '20:9' => 4,
        '21:9' => 5,
        _ => aspectMode,
      };
    }

    return base.copyWith(
      resolutionScaleX100: scaleX100,
      aspectMode: aspectMode,
      pgxpMode: pgxpMode,
      pgxpVertexCache: enabledOpt('beetle_psx_hw_pgxp_vertex', base.pgxpVertexCache),
      pgxpPerspectiveTex: enabledOpt('beetle_psx_hw_pgxp_texture', base.pgxpPerspectiveTex),
      widescreenHack: widescreen,
      adaptiveSmoothing: enabledOpt('beetle_psx_hw_adaptive_smoothing', base.adaptiveSmoothing),
      mdecYuvFilter: enabledOpt('beetle_psx_hw_mdec_yuv', base.mdecYuvFilter),
      hdTexturesEnabled: hdTextures,
      hdDumpEnabled: hdDump,
      skipBios: enabledOpt('beetle_psx_hw_skip_bios', base.skipBios),
      gteOverclock: enabledOpt('beetle_psx_hw_gte_overclock', base.gteOverclock),
      cpuOverclockPct: cpuOc,
      cdSpeedup: cdSpeed,
    );
  }

  static Future<BeetleMetalSettings> loadSettings({String? gameKey}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefSettingsJson);
      final libretroGlobal = await _readLibretroPs1Values();
      BeetleMetalSettings settings;
      if (raw == null || raw.isEmpty) {
        settings = _applyLibretroValues(
          BeetleMetalSettings.defaults,
          libretroGlobal,
          applyResolution: true,
          applyAllOptions: true,
        );
      } else {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          settings = BeetleMetalSettings.fromJson(decoded);
          // Migration safeguard: until the user explicitly chooses a resolution in
          // Metal UI or the Metal pause menu, honor the player's Beetle HW resolution
          // (e.g. 16x), even if IPA 915 previously saved the old 4x default.
          if (!settings.resolutionExplicit) {
            final hwScale = _parseScaleFromLibretroOption(
              libretroGlobal['beetle_psx_hw_internal_resolution'],
            );
            if (hwScale != null && hwScale != settings.resolutionScaleX100) {
              settings = settings.copyWith(resolutionScaleX100: hwScale);
            }
          }
        } else {
          settings = _applyLibretroValues(
            BeetleMetalSettings.defaults,
            libretroGlobal,
            applyResolution: true,
            applyAllOptions: true,
          );
        }
      }

      // Preserve per-game enhancements, HD texture switches & overrides from Config/Games/Beetle PSX HW.json
      if (gameKey != null && gameKey.isNotEmpty) {
        final gamesOnly = await _readPerGameLibretroPs1Values(gameKey);
        if (gamesOnly.isNotEmpty) {
          settings = _applyLibretroValues(
            settings,
            gamesOnly,
            applyResolution: !settings.resolutionExplicit,
            applyAllOptions: true,
          );
        }
        // Apply per-game independent Port 1 / Port 2 & analog stick overrides
        final allCtrl = await loadAllGameControllerOverrides();
        final perGameCtrl = allCtrl[gameKey];
        if (perGameCtrl != null) {
          settings = settings.copyWith(
            port1ControllerMode: perGameCtrl['p1'] ?? settings.port1ControllerMode,
            port2ControllerMode: perGameCtrl['p2'] ?? settings.port2ControllerMode,
            leftStickToDpad: perGameCtrl['ls'] ?? settings.leftStickToDpad,
            rightStickCameraMode: perGameCtrl['rs'] ?? settings.rightStickCameraMode,
          );
        }
      }
      return settings;
    } catch (_) {
      return BeetleMetalSettings.defaults;
    }
  }

  static Future<void> saveSettings(BeetleMetalSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefSettingsJson, jsonEncode(settings.toJson()));
  }

  /// True when the user selected Beetle Metal Native AND `BeetleMetalCore.framework`
  /// is bundled on this iOS build (system-independent check for unified catalogs).
  static Future<bool> isMetalNativeActive() async {
    if (!Platform.isIOS) return false;
    final settings = await loadSettings();
    if (settings.backend != Ps1EngineBackend.metalNative) return false;
    final probe = await availability();
    return probe.available;
  }

  /// True when the user selected Beetle Metal Native AND `BeetleMetalCore.framework`
  /// is bundled on this iOS build. Does NOT silently override an explicit Libretro choice.
  static Future<bool> shouldLaunchMetalNative(SystemModel system) async {
    if (!isPlayStation1System(system)) return false;
    return isMetalNativeActive();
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

  static Future<Directory> savesDirectory() async {
    final base = await LibretroInternalService.savesDirectory();
    final dir = Directory(p.join(base.path, 'Beetle PSX HW'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<Directory> statesDirectory() async {
    final base = await LibretroInternalService.statesDirectory();
    final dir = Directory(p.join(base.path, 'Beetle PSX HW'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<Map<String, dynamic>> _readBundledIdentity() async {
    try {
      final file = File(p.join(p.dirname(Platform.resolvedExecutable), 'BeetleMetal-native-identity.json'));
      if (!await file.exists()) return const <String, dynamic>{};
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map ? Map<String, dynamic>.from(decoded) : const <String, dynamic>{};
    } catch (_) {
      return const <String, dynamic>{};
    }
  }

  static Future<File> liveDebugLogFile() async {
    // Write to RewindBox's canonical PS1 LiveDebug session log (matching AzaharMetalCore's
    // Diagnostics/Nintendo3DS/Libretro/session.log convention) while tagging every line with
    // explicit engine=BeetleMetalCore so LiveDebug captures telemetry without collector changes.
    final dir = await DiagnosticsDirectory.directory(system: 'PS1', service: 'Libretro');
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

  static Future<({bool ok, bool pairingExpired})> _tryPrepareJit() async {
    if (!Platform.isIOS) return (ok: false, pairingExpired: false);
    try {
      await LocalDevVpnRouteService.ensureReachable();
    } catch (e) {
      _log.i('[BeetleMetal] LocalDevVPN unavailable ($e); launching in Interpreter + Metal 4 mode.');
      return (ok: false, pairingExpired: false);
    }
    if (!await PairingFileService.hasStoredPairingFile()) {
      _log.i('[BeetleMetal] No stored pairing file; launching in Interpreter + Metal 4 mode.');
      return (ok: false, pairingExpired: false);
    }
    try {
      final pairing = await PairingFileService.storedFile();
      final facts = await BeetleMetalInternalBridge.prepareJit(
        pairingFilePath: pairing.path,
        bytes: _jitArenaBytes,
      );
      final ok = facts['success'] == true;
      final detail = '${facts['code'] ?? ''} ${facts['failure'] ?? ''} ${facts['message'] ?? ''}';
      _log.i(
        '[BeetleMetal] Lightrec 16 MiB JIT prepare: success=$ok mode=${facts['mode']} '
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
      _log.w('[BeetleMetal] JIT prepare exception ($e); continuing in Interpreter mode.');
      final expired =
          LaunchPrerequisites.classifyPostRouteFailure('$e') ==
              LaunchPrerequisite.pairingFileExpired;
      return (ok: false, pairingExpired: expired);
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

    _ensureLiveConfigPersistence();
    final gameKey = 'ps1/${game.romname}';
    final settings = await loadSettings(gameKey: gameKey);
    final sysDir = await LibretroInternalService.systemDirectory();
    final libretroSavesDir = await LibretroInternalService.savesDirectory();
    final libretroConfigDir = await LibretroInternalService.configDirectory();
    final savesDir = await savesDirectory();
    final statesDir = await statesDirectory();
    final cheatsDir = await LibretroInternalService.cheatsDirectory();
    final skinsDir = await LibretroInternalService.skinsDirectory();
    final frontendDir = await LibretroInternalService.frontendDirectory();
    final cacheDir = await cacheDirectory();
    final logFile = await liveDebugLogFile();
    final identity = await _readBundledIdentity();

    final raLaunch = await RetroAchievementsSessionService.shared.prepareLaunch(
      engine: 'beetle_metal',
      system: 'ps1',
      core: 'beetle_metal',
      language: locale.toLanguageTag(),
      contentPath: romPath,
    );
    String? raGameHash;
    if (raLaunch['enabled'] == true) {
      const int kRaConsolePlayStation = 12;
      final normalizedRom = p.normalize(romPath);
      try {
        // 1. Fast cached native rcheevos hash (algorithm >= 2) if already computed
        final rec = await RetroAchievementsHashService.identityStore.rom(romPath);
        if (rec != null &&
            rec.hash != null &&
            rec.hash!.isNotEmpty &&
            rec.algorithm >= RetroAchievementsNativeHash.algorithm) {
          raGameHash = rec.hash;
        }
      } catch (_) {}
      final lowerRom = normalizedRom.toLowerCase();
      final isArchive = lowerRom.endsWith('.zip') || lowerRom.endsWith('.7z');
      if ((raGameHash == null || raGameHash.isEmpty) && isArchive) {
        try {
          raGameHash = await RetroAchievementsHashService.generateHashForGame(
            game,
          ).timeout(const Duration(seconds: 15), onTimeout: () => null);
        } catch (e) {
          _log.w('[BeetleMetal] RA archive hash failed ($e); falling back.');
        }
      }
      if ((raGameHash == null || raGameHash.isEmpty) &&
          !isArchive &&
          RetroAchievementsNativeHash.available) {
        try {
          // 2. Direct native rcheevos + RBDiscHashReader (.chd/.cue/.bin/.pbp/.ccd/.m3u) for PS1 (console 12)
          raGameHash = await RetroAchievementsNativeHash.hash(
            normalizedRom,
            kRaConsolePlayStation,
          ).timeout(const Duration(seconds: 15), onTimeout: () => null);
          if (raGameHash != null && raGameHash.isNotEmpty) {
            try {
              await RetroAchievementsHashService.identityStore.saveHash(
                romPath,
                raGameHash,
                consoleId: kRaConsolePlayStation,
                algorithm: RetroAchievementsNativeHash.algorithm,
              );
            } catch (_) {}
          }
        } catch (e) {
          _log.w('[BeetleMetal] RA native disc hash failed ($e); falling back.');
        }
      }
      if ((raGameHash == null || raGameHash.isEmpty) &&
          !isArchive &&
          !RetroAchievementsNativeHash.available) {
        try {
          raGameHash = await RetroAchievementsHashService.generateHashForGame(
            game,
          ).timeout(const Duration(seconds: 15), onTimeout: () => null);
        } catch (e) {
          _log.w('[BeetleMetal] RA pre-hash skipped ($e); native rcheevos will identify file.');
        }
      }
    }

    final jitResult = await _tryPrepareJit();
    final jitPrepared = jitResult.ok;

    // Write real BeetleMetalCore identity header to Diagnostics/PS1/Libretro/session.log
    try {
      final utcNow = DateTime.now().toUtc().toIso8601String();
      final header =
          '$utcNow [beetle-metal] identity engine=BeetleMetalCore backend=${settings.rendererMode == 0 ? 'metal' : 'software'} '
          'run=${identity['run'] ?? 'unknown'} artifact=${identity['artifact'] ?? 'unknown'} '
          'fingerprint=${identity['packagedFingerprint'] ?? 'unknown'} '
          'source=${identity['source'] ?? 'unknown'} '
          'scale=${settings.resolutionScaleX100 / 100.0}x explicit=${settings.resolutionExplicit} '
          'jit_prepared=$jitPrepared p1=${settings.port1ControllerMode} p2=${settings.port2ControllerMode} '
          'ls_dpad=${settings.leftStickToDpad} rs_cam=${settings.rightStickCameraMode} rom=${p.basename(romPath)}\n';
      await logFile.writeAsString(header, mode: FileMode.append, flush: true);
    } catch (_) {}

    try {
      final res = await BeetleMetalInternalBridge.launch(<String, Object?>{
        ...raLaunch,
        if (raGameHash != null && raGameHash.isNotEmpty) 'raGameHash': raGameHash,
        'romPath': p.normalize(romPath),
        'systemDir': sysDir.path,
        'savesDir': savesDir.path,
        'libretroSavesDir': libretroSavesDir.path,
        'libretroConfigDir': libretroConfigDir.path,
        'statesDir': statesDir.path,
        'cheatsDir': cheatsDir.path,
        'skinsDir': skinsDir.path,
        'frontendDir': frontendDir.path,
        'gameKey': gameKey,
        'gameTitle': game.name.trim().isNotEmpty
            ? game.name.trim()
            : p.basenameWithoutExtension(romPath),
        'uiLocale': locale.toLanguageTag(),
        'cacheDir': cacheDir.path,
        'logPath': logFile.path,
        'enableJit': jitPrepared,
        'port1ControllerMode': settings.port1ControllerMode,
        'port2ControllerMode': settings.port2ControllerMode,
        'rightStickCameraMode': settings.rightStickCameraMode,
        'graphics': settings.toJson(),
      });

      if (res['success'] == true) {
        final jitInstalled = res['jitInstalled'] == true;
        final jitActive = res['jitActive'] == true;
        final scale = (res['resolutionScaleX100'] as num?)?.toInt() ?? settings.resolutionScaleX100;
        final ver = res['coreVersion']?.toString() ?? 'BeetleMetalCore';
        _log.i(
          '[BeetleMetal] Session running: $ver engine=BeetleMetalCore '
          'fingerprint=${identity['packagedFingerprint'] ?? 'unknown'} '
          'scale=${scale / 100.0}x jit_installed=$jitInstalled jit_executing=$jitActive',
        );
        return BeetleMetalLaunchOutcome.ok(
          jitActive: jitActive,
          resolutionScaleX100: scale,
          coreVersion: ver,
          jitPairingExpired: jitResult.pairingExpired,
        );
      }

      await RetroAchievementsSessionService.shared.finishLaunch(raLaunch);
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
      await RetroAchievementsSessionService.shared.finishLaunch(raLaunch);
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
