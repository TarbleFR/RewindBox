import 'dart:io';

import 'package:armsx2_internal_bridge/armsx2_internal_bridge.dart';
import 'package:path/path.dart' as path;

import 'armsx2_internal_service.dart';

/// ARMSX2 hardware/software graphics backend (`[EmuCore/GS] Renderer`).
///
/// Metal (`17`) is the strict default on iOS. Vulkan (`14`) dynamically loads
/// RewindBox's bundled `MoltenVK.framework`. Software (`13`) is CPU rendering.
enum Armsx2Renderer {
  metal(17),
  vulkan(14),
  software(13);

  const Armsx2Renderer(this.iniValue);

  final int iniValue;

  static Armsx2Renderer fromIniValue(int? raw) {
    return switch (raw) {
      14 => Armsx2Renderer.vulkan,
      13 => Armsx2Renderer.software,
      _ => Armsx2Renderer.metal,
    };
  }
}

/// Hardware & runtime graphics capabilities reported by the native iOS bridge
/// without loading `ARMSX2Core.framework`.
class Armsx2GraphicsAvailability {
  const Armsx2GraphicsAvailability({
    required this.corePresent,
    required this.metalAvailable,
    required this.gpuName,
    required this.metalFXAvailable,
    required this.moltenVKAvailable,
    required this.defaultRenderer,
  });

  static const Armsx2GraphicsAvailability unknown = Armsx2GraphicsAvailability(
    corePresent: false,
    metalAvailable: true,
    gpuName: '',
    metalFXAvailable: false,
    moltenVKAvailable: false,
    defaultRenderer: Armsx2Renderer.metal,
  );

  final bool corePresent;
  final bool metalAvailable;
  final String gpuName;
  final bool metalFXAvailable;
  final bool moltenVKAvailable;
  final Armsx2Renderer defaultRenderer;

  factory Armsx2GraphicsAvailability.fromMap(Map<String, dynamic> map) {
    return Armsx2GraphicsAvailability(
      corePresent: map['corePresent'] == true,
      metalAvailable: map['metalAvailable'] != false,
      gpuName: (map['gpuName'] as String?) ?? '',
      metalFXAvailable: map['metalFXAvailable'] == true,
      moltenVKAvailable: map['moltenVKAvailable'] == true,
      defaultRenderer: Armsx2Renderer.fromIniValue(
        (map['defaultRenderer'] as num?)?.toInt(),
      ),
    );
  }
}

/// Complete typed representation of ARMSX2's `[EmuCore/GS]` Metal, Vulkan and
/// hardware/software graphics settings. Every key and default matches pinned
/// ARMSX2 iOSv2.7.0 (`pcsx2/Pcsx2Config.cpp` & `pcsx2/Config.h`).
class Armsx2GraphicsSettings {
  const Armsx2GraphicsSettings({
    // Renderer & Frame Pacing
    this.renderer = Armsx2Renderer.metal,
    this.gsSplitChoice = 0,
    this.synchronousMtgs = false,
    this.vsyncEnable = false,
    this.disableMailboxPresentation = false,
    this.vsyncQueueSize = 2,
    this.skipDuplicateFrames = true,
    this.syncToHostRefreshRate = false,

    // Resolution & Upscaling (MetalFX / FSR1 / SGSR / RAISR)
    this.upscaleMultiplier = 1.0,
    this.extendedUpscalingMultipliers = false,
    this.upscaler = 0,
    this.metalFXQuality = 1,
    this.textureUpscale = 0,
    this.integerScaling = false,
    this.trimUpscaledEdges = false,

    // Texture Filtering & Post-Processing
    this.filter = 2,
    this.triFilter = -1,
    this.maxAnisotropy = 0,
    this.hwMipmap = true,
    this.fxaa = false,
    this.casMode = 0,
    this.casSharpness = 50,
    this.fsrSharpness = 50,
    this.sgsrSharpness = 50,
    this.tvShader = 0,

    // Metal / Vulkan Hardware Pipeline & Accuracy
    this.accurateBlendingUnit = 1,
    this.ditheringPs2 = 2,
    this.hwAccurateAlphaTest = false,
    this.hwAa1 = false,
    this.hwDownloadMode = 0,
    this.texturePreloading = 2,
    this.hwSpinGpuForReadbacks = false,
    this.hwSpinCpuForReadbacks = false,
    this.disableShaderCache = false,
    this.precompilePipelines = false,
    this.disableFramebufferFetch = false,
    this.coalesceRenderPasses = false,
    this.disableVertexShaderExpand = false,
    this.hwRov = false,
    this.hwRovBarriersVk = false,
    this.overrideTextureBarriers = -1,
    this.depthFeedbackMode = 1,

    // Display, Aspect Ratio & PCRTC
    this.aspectRatio = 'Auto 4:3/3:2',
    this.fmvAspectRatioSwitch = 'Off',
    this.displayRotation = '0',
    this.deinterlaceMode = 0,
    this.linearPresentMode = 1,
    this.pcrtcOffsets = false,
    this.pcrtcOverscan = false,
    this.pcrtcAntiblur = true,
    this.disableInterlaceOffset = false,
    this.movieCombDeinterlace = false,

    // Shade Boost
    this.shadeBoost = false,
    this.shadeBoostBrightness = 50,
    this.shadeBoostContrast = 50,
    this.shadeBoostSaturation = 50,
    this.shadeBoostGamma = 50,

    // Advanced Upscaling & Software Fixes
    this.halfPixelOffset = 0,
    this.roundSpriteOffset = 0,
    this.textureInsideRt = 0,
    this.limit24BitDepth = 0,
    this.nativeScaling = 0,
    this.cpuClutRender = 0,
    this.gpuTargetClutMode = 0,
    this.bilinearHack = 0,
    this.cpuSpriteRenderBw = 0,
    this.cpuSpriteRenderLevel = 0,
    this.tcOffsetX = 0,
    this.tcOffsetY = 0,
    this.skipDrawStart = 0,
    this.skipDrawEnd = 0,
    this.autoFlushLevel = 0,
    this.extraThreads = 2,
    this.autoFlushSw = true,
    this.swMipmap = true,
  });

  static const Armsx2GraphicsSettings defaults = Armsx2GraphicsSettings();

  // Renderer & Frame Pacing
  final Armsx2Renderer renderer;
  final int gsSplitChoice;
  final bool synchronousMtgs;
  final bool vsyncEnable;
  final bool disableMailboxPresentation;
  final int vsyncQueueSize;
  final bool skipDuplicateFrames;
  final bool syncToHostRefreshRate;

  // Resolution & Upscaling
  final double upscaleMultiplier;
  final bool extendedUpscalingMultipliers;
  final int upscaler;
  final int metalFXQuality;
  final int textureUpscale;
  final bool integerScaling;
  final bool trimUpscaledEdges;

  // Texture Filtering & Post-Processing
  final int filter;
  final int triFilter;
  final int maxAnisotropy;
  final bool hwMipmap;
  final bool fxaa;
  final int casMode;
  final int casSharpness;
  final int fsrSharpness;
  final int sgsrSharpness;
  final int tvShader;

  // Metal / Vulkan Hardware Pipeline & Accuracy
  final int accurateBlendingUnit;
  final int ditheringPs2;
  final bool hwAccurateAlphaTest;
  final bool hwAa1;
  final int hwDownloadMode;
  final int texturePreloading;
  final bool hwSpinGpuForReadbacks;
  final bool hwSpinCpuForReadbacks;
  final bool disableShaderCache;
  final bool precompilePipelines;
  final bool disableFramebufferFetch;
  final bool coalesceRenderPasses;
  final bool disableVertexShaderExpand;
  final bool hwRov;
  final bool hwRovBarriersVk;
  final int overrideTextureBarriers;
  final int depthFeedbackMode;

  // Display, Aspect Ratio & PCRTC
  final String aspectRatio;
  final String fmvAspectRatioSwitch;
  final String displayRotation;
  final int deinterlaceMode;
  final int linearPresentMode;
  final bool pcrtcOffsets;
  final bool pcrtcOverscan;
  final bool pcrtcAntiblur;
  final bool disableInterlaceOffset;
  final bool movieCombDeinterlace;

  // Shade Boost
  final bool shadeBoost;
  final int shadeBoostBrightness;
  final int shadeBoostContrast;
  final int shadeBoostSaturation;
  final int shadeBoostGamma;

  // Advanced Upscaling & Software Fixes
  final int halfPixelOffset;
  final int roundSpriteOffset;
  final int textureInsideRt;
  final int limit24BitDepth;
  final int nativeScaling;
  final int cpuClutRender;
  final int gpuTargetClutMode;
  final int bilinearHack;
  final int cpuSpriteRenderBw;
  final int cpuSpriteRenderLevel;
  final int tcOffsetX;
  final int tcOffsetY;
  final int skipDrawStart;
  final int skipDrawEnd;
  final int autoFlushLevel;
  final int extraThreads;
  final bool autoFlushSw;
  final bool swMipmap;

  Armsx2GraphicsSettings copyWith({
    Armsx2Renderer? renderer,
    int? gsSplitChoice,
    bool? synchronousMtgs,
    bool? vsyncEnable,
    bool? disableMailboxPresentation,
    int? vsyncQueueSize,
    bool? skipDuplicateFrames,
    bool? syncToHostRefreshRate,
    double? upscaleMultiplier,
    bool? extendedUpscalingMultipliers,
    int? upscaler,
    int? metalFXQuality,
    int? textureUpscale,
    bool? integerScaling,
    bool? trimUpscaledEdges,
    int? filter,
    int? triFilter,
    int? maxAnisotropy,
    bool? hwMipmap,
    bool? fxaa,
    int? casMode,
    int? casSharpness,
    int? fsrSharpness,
    int? sgsrSharpness,
    int? tvShader,
    int? accurateBlendingUnit,
    int? ditheringPs2,
    bool? hwAccurateAlphaTest,
    bool? hwAa1,
    int? hwDownloadMode,
    int? texturePreloading,
    bool? hwSpinGpuForReadbacks,
    bool? hwSpinCpuForReadbacks,
    bool? disableShaderCache,
    bool? precompilePipelines,
    bool? disableFramebufferFetch,
    bool? coalesceRenderPasses,
    bool? disableVertexShaderExpand,
    bool? hwRov,
    bool? hwRovBarriersVk,
    int? overrideTextureBarriers,
    int? depthFeedbackMode,
    String? aspectRatio,
    String? fmvAspectRatioSwitch,
    String? displayRotation,
    int? deinterlaceMode,
    int? linearPresentMode,
    bool? pcrtcOffsets,
    bool? pcrtcOverscan,
    bool? pcrtcAntiblur,
    bool? disableInterlaceOffset,
    bool? movieCombDeinterlace,
    bool? shadeBoost,
    int? shadeBoostBrightness,
    int? shadeBoostContrast,
    int? shadeBoostSaturation,
    int? shadeBoostGamma,
    int? halfPixelOffset,
    int? roundSpriteOffset,
    int? textureInsideRt,
    int? limit24BitDepth,
    int? nativeScaling,
    int? cpuClutRender,
    int? gpuTargetClutMode,
    int? bilinearHack,
    int? cpuSpriteRenderBw,
    int? cpuSpriteRenderLevel,
    int? tcOffsetX,
    int? tcOffsetY,
    int? skipDrawStart,
    int? skipDrawEnd,
    int? autoFlushLevel,
    int? extraThreads,
    bool? autoFlushSw,
    bool? swMipmap,
  }) {
    return Armsx2GraphicsSettings(
      renderer: renderer ?? this.renderer,
      gsSplitChoice: gsSplitChoice ?? this.gsSplitChoice,
      synchronousMtgs: synchronousMtgs ?? this.synchronousMtgs,
      vsyncEnable: vsyncEnable ?? this.vsyncEnable,
      disableMailboxPresentation:
          disableMailboxPresentation ?? this.disableMailboxPresentation,
      vsyncQueueSize: vsyncQueueSize ?? this.vsyncQueueSize,
      skipDuplicateFrames: skipDuplicateFrames ?? this.skipDuplicateFrames,
      syncToHostRefreshRate:
          syncToHostRefreshRate ?? this.syncToHostRefreshRate,
      upscaleMultiplier: upscaleMultiplier ?? this.upscaleMultiplier,
      extendedUpscalingMultipliers:
          extendedUpscalingMultipliers ?? this.extendedUpscalingMultipliers,
      upscaler: upscaler ?? this.upscaler,
      metalFXQuality: metalFXQuality ?? this.metalFXQuality,
      textureUpscale: textureUpscale ?? this.textureUpscale,
      integerScaling: integerScaling ?? this.integerScaling,
      trimUpscaledEdges: trimUpscaledEdges ?? this.trimUpscaledEdges,
      filter: filter ?? this.filter,
      triFilter: triFilter ?? this.triFilter,
      maxAnisotropy: maxAnisotropy ?? this.maxAnisotropy,
      hwMipmap: hwMipmap ?? this.hwMipmap,
      fxaa: fxaa ?? this.fxaa,
      casMode: casMode ?? this.casMode,
      casSharpness: casSharpness ?? this.casSharpness,
      fsrSharpness: fsrSharpness ?? this.fsrSharpness,
      sgsrSharpness: sgsrSharpness ?? this.sgsrSharpness,
      tvShader: tvShader ?? this.tvShader,
      accurateBlendingUnit: accurateBlendingUnit ?? this.accurateBlendingUnit,
      ditheringPs2: ditheringPs2 ?? this.ditheringPs2,
      hwAccurateAlphaTest: hwAccurateAlphaTest ?? this.hwAccurateAlphaTest,
      hwAa1: hwAa1 ?? this.hwAa1,
      hwDownloadMode: hwDownloadMode ?? this.hwDownloadMode,
      texturePreloading: texturePreloading ?? this.texturePreloading,
      hwSpinGpuForReadbacks:
          hwSpinGpuForReadbacks ?? this.hwSpinGpuForReadbacks,
      hwSpinCpuForReadbacks:
          hwSpinCpuForReadbacks ?? this.hwSpinCpuForReadbacks,
      disableShaderCache: disableShaderCache ?? this.disableShaderCache,
      precompilePipelines: precompilePipelines ?? this.precompilePipelines,
      disableFramebufferFetch:
          disableFramebufferFetch ?? this.disableFramebufferFetch,
      coalesceRenderPasses: coalesceRenderPasses ?? this.coalesceRenderPasses,
      disableVertexShaderExpand:
          disableVertexShaderExpand ?? this.disableVertexShaderExpand,
      hwRov: hwRov ?? this.hwRov,
      hwRovBarriersVk: hwRovBarriersVk ?? this.hwRovBarriersVk,
      overrideTextureBarriers:
          overrideTextureBarriers ?? this.overrideTextureBarriers,
      depthFeedbackMode: depthFeedbackMode ?? this.depthFeedbackMode,
      aspectRatio: aspectRatio ?? this.aspectRatio,
      fmvAspectRatioSwitch: fmvAspectRatioSwitch ?? this.fmvAspectRatioSwitch,
      displayRotation: displayRotation ?? this.displayRotation,
      deinterlaceMode: deinterlaceMode ?? this.deinterlaceMode,
      linearPresentMode: linearPresentMode ?? this.linearPresentMode,
      pcrtcOffsets: pcrtcOffsets ?? this.pcrtcOffsets,
      pcrtcOverscan: pcrtcOverscan ?? this.pcrtcOverscan,
      pcrtcAntiblur: pcrtcAntiblur ?? this.pcrtcAntiblur,
      disableInterlaceOffset:
          disableInterlaceOffset ?? this.disableInterlaceOffset,
      movieCombDeinterlace: movieCombDeinterlace ?? this.movieCombDeinterlace,
      shadeBoost: shadeBoost ?? this.shadeBoost,
      shadeBoostBrightness: shadeBoostBrightness ?? this.shadeBoostBrightness,
      shadeBoostContrast: shadeBoostContrast ?? this.shadeBoostContrast,
      shadeBoostSaturation: shadeBoostSaturation ?? this.shadeBoostSaturation,
      shadeBoostGamma: shadeBoostGamma ?? this.shadeBoostGamma,
      halfPixelOffset: halfPixelOffset ?? this.halfPixelOffset,
      roundSpriteOffset: roundSpriteOffset ?? this.roundSpriteOffset,
      textureInsideRt: textureInsideRt ?? this.textureInsideRt,
      limit24BitDepth: limit24BitDepth ?? this.limit24BitDepth,
      nativeScaling: nativeScaling ?? this.nativeScaling,
      cpuClutRender: cpuClutRender ?? this.cpuClutRender,
      gpuTargetClutMode: gpuTargetClutMode ?? this.gpuTargetClutMode,
      bilinearHack: bilinearHack ?? this.bilinearHack,
      cpuSpriteRenderBw: cpuSpriteRenderBw ?? this.cpuSpriteRenderBw,
      cpuSpriteRenderLevel: cpuSpriteRenderLevel ?? this.cpuSpriteRenderLevel,
      tcOffsetX: tcOffsetX ?? this.tcOffsetX,
      tcOffsetY: tcOffsetY ?? this.tcOffsetY,
      skipDrawStart: skipDrawStart ?? this.skipDrawStart,
      skipDrawEnd: skipDrawEnd ?? this.skipDrawEnd,
      autoFlushLevel: autoFlushLevel ?? this.autoFlushLevel,
      extraThreads: extraThreads ?? this.extraThreads,
      autoFlushSw: autoFlushSw ?? this.autoFlushSw,
      swMipmap: swMipmap ?? this.swMipmap,
    );
  }

  static bool _bool(Map<String, String> m, String key, bool fallback) {
    final v = m[key]?.trim().toLowerCase();
    if (v == null || v.isEmpty) return fallback;
    if (v == 'true' || v == '1' || v == 'yes') return true;
    if (v == 'false' || v == '0' || v == 'no') return false;
    return fallback;
  }

  static int _int(Map<String, String> m, String key, int fallback, int min, int max) {
    final parsed = int.tryParse(m[key]?.trim() ?? '');
    if (parsed == null) return fallback;
    return parsed.clamp(min, max);
  }

  static double _double(
    Map<String, String> m,
    String key,
    double fallback,
    double min,
    double max,
  ) {
    final parsed = double.tryParse(m[key]?.trim() ?? '');
    if (parsed == null || !parsed.isFinite) return fallback;
    return parsed.clamp(min, max);
  }

  static String _str(
    Map<String, String> m,
    String key,
    String fallback,
    Set<String> allowed,
  ) {
    final v = m[key]?.trim();
    if (v != null && allowed.contains(v)) return v;
    return fallback;
  }

  static const Set<String> aspectRatios = {
    'Auto 4:3/3:2',
    '4:3',
    '16:9',
    '10:7',
    '21:9',
    '20:9',
    '19.5:9',
    'Stretch',
  };

  static const Set<String> fmvAspectRatios = {
    'Off',
    'Auto 4:3/3:2',
    '4:3',
    '16:9',
    '10:7',
    '21:9',
    '20:9',
    '19.5:9',
  };

  static const Set<String> rotations = {'0', '90', '180', '270'};

  factory Armsx2GraphicsSettings.fromIniMap(Map<String, String> m) {
    final rawAniso = int.tryParse(m['MaxAnisotropy']?.trim() ?? '') ?? 0;
    final aniso = const {0, 2, 4, 8, 16}.contains(rawAniso) ? rawAniso : 0;
    // ARMSX2 iOSv2.7.0 replaced GSBackThreadMode (0/1) with GSSplitChoice (0=Auto, 1=On, 2=Off).
    final int splitChoice = m.containsKey('GSSplitChoice')
        ? _int(m, 'GSSplitChoice', 0, 0, 2)
        : (_int(m, 'GSBackThreadMode', 0, 0, 1) == 1 ? 1 : 0);
    return Armsx2GraphicsSettings(
      renderer: Armsx2Renderer.fromIniValue(
        int.tryParse(m['Renderer']?.trim() ?? ''),
      ),
      gsSplitChoice: splitChoice,
      synchronousMtgs: _bool(m, 'SynchronousMTGS', false),
      vsyncEnable: _bool(m, 'VsyncEnable', false),
      disableMailboxPresentation: _bool(m, 'DisableMailboxPresentation', false),
      vsyncQueueSize: _int(m, 'VsyncQueueSize', 2, 0, 16),
      skipDuplicateFrames: _bool(m, 'SkipDuplicateFrames', true),
      syncToHostRefreshRate: _bool(m, 'SyncToHostRefreshRate', false),
      upscaleMultiplier: _double(m, 'upscale_multiplier', 1.0, 0.25, 8.0),
      extendedUpscalingMultipliers:
          _bool(m, 'ExtendedUpscalingMultipliers', false),
      upscaler: _int(m, 'Upscaler', 0, 0, 4),
      metalFXQuality: _int(m, 'MetalFXQuality', 1, 0, 2),
      textureUpscale: _int(m, 'TextureUpscale', 0, 0, 2),
      integerScaling: _bool(m, 'IntegerScaling', false),
      trimUpscaledEdges: _bool(m, 'TrimUpscaledEdges', false),
      filter: _int(m, 'filter', 2, 0, 3),
      triFilter: _int(m, 'TriFilter', -1, -1, 2),
      maxAnisotropy: aniso,
      hwMipmap: _bool(m, 'hw_mipmap', true),
      fxaa: _bool(m, 'fxaa', false),
      casMode: _int(m, 'CASMode', 0, 0, 2),
      casSharpness: _int(m, 'CASSharpness', 50, 0, 100),
      fsrSharpness: _int(m, 'FSRSharpness', 50, 0, 100),
      sgsrSharpness: _int(m, 'SGSRSharpness', 50, 0, 100),
      tvShader: _int(m, 'TVShader', 0, 0, 7),
      accurateBlendingUnit: _int(m, 'accurate_blending_unit', 1, 0, 5),
      ditheringPs2: _int(m, 'dithering_ps2', 2, 0, 2),
      hwAccurateAlphaTest: _bool(m, 'HWAccurateAlphaTest', false),
      hwAa1: _bool(m, 'HWAA1', false),
      hwDownloadMode: _int(m, 'HWDownloadMode', 0, 0, 5),
      texturePreloading: _int(m, 'texture_preloading', 2, 0, 2),
      hwSpinGpuForReadbacks: _bool(m, 'HWSpinGPUForReadbacks', false),
      hwSpinCpuForReadbacks: _bool(m, 'HWSpinCPUForReadbacks', false),
      disableShaderCache: _bool(m, 'DisableShaderCache', false),
      precompilePipelines: _bool(m, 'PrecompilePipelines', false),
      disableFramebufferFetch: _bool(m, 'DisableFramebufferFetch', false),
      coalesceRenderPasses: _bool(m, 'CoalesceRenderPasses', false),
      disableVertexShaderExpand: _bool(m, 'DisableVertexShaderExpand', false),
      hwRov: _bool(m, 'HWROV', false),
      hwRovBarriersVk: _bool(m, 'HWROVBarriersVK', false),
      overrideTextureBarriers: _int(m, 'OverrideTextureBarriers', -1, -1, 1),
      depthFeedbackMode: _int(m, 'DepthFeedbackMode', 1, 0, 3),
      aspectRatio: _str(m, 'AspectRatio', 'Auto 4:3/3:2', aspectRatios),
      fmvAspectRatioSwitch:
          _str(m, 'FMVAspectRatioSwitch', 'Off', fmvAspectRatios),
      displayRotation: _str(m, 'DisplayRotation', '0', rotations),
      deinterlaceMode: _int(m, 'deinterlace_mode', 0, 0, 9),
      linearPresentMode: _int(m, 'linear_present_mode', 1, 0, 2),
      pcrtcOffsets: _bool(m, 'pcrtc_offsets', false),
      pcrtcOverscan: _bool(m, 'pcrtc_overscan', false),
      pcrtcAntiblur: _bool(m, 'pcrtc_antiblur', true),
      disableInterlaceOffset: _bool(m, 'disable_interlace_offset', false),
      movieCombDeinterlace: _bool(m, 'movie_comb_deinterlace', false),
      shadeBoost: _bool(m, 'ShadeBoost', false),
      shadeBoostBrightness: _int(m, 'ShadeBoost_Brightness', 50, 1, 100),
      shadeBoostContrast: _int(m, 'ShadeBoost_Contrast', 50, 1, 100),
      shadeBoostSaturation: _int(m, 'ShadeBoost_Saturation', 50, 1, 100),
      shadeBoostGamma: _int(m, 'ShadeBoost_Gamma', 50, 1, 100),
      halfPixelOffset: _int(m, 'UserHacks_HalfPixelOffset', 0, 0, 5),
      roundSpriteOffset: _int(m, 'UserHacks_round_sprite_offset', 0, 0, 2),
      textureInsideRt: _int(m, 'UserHacks_TextureInsideRt', 0, 0, 2),
      limit24BitDepth: _int(m, 'UserHacks_Limit24BitDepth', 0, 0, 2),
      nativeScaling: _int(m, 'UserHacks_native_scaling', 0, 0, 4),
      cpuClutRender: _int(m, 'UserHacks_CPUCLUTRender', 0, 0, 2),
      gpuTargetClutMode: _int(m, 'UserHacks_GPUTargetCLUTMode', 0, 0, 2),
      bilinearHack: _int(m, 'UserHacks_BilinearHack', 0, 0, 2),
      cpuSpriteRenderBw: _int(m, 'UserHacks_CPUSpriteRenderBW', 0, 0, 10),
      cpuSpriteRenderLevel: _int(m, 'UserHacks_CPUSpriteRenderLevel', 0, 0, 2),
      tcOffsetX: _int(m, 'UserHacks_TCOffsetX', 0, -4096, 4096),
      tcOffsetY: _int(m, 'UserHacks_TCOffsetY', 0, -4096, 4096),
      skipDrawStart: _int(m, 'UserHacks_SkipDraw_Start', 0, 0, 5000),
      skipDrawEnd: _int(m, 'UserHacks_SkipDraw_End', 0, 0, 5000),
      autoFlushLevel: _int(m, 'UserHacks_AutoFlushLevel', 0, 0, 2),
      extraThreads: _int(m, 'extrathreads', 2, 0, 8),
      autoFlushSw: _bool(m, 'autoflush_sw', true),
      swMipmap: _bool(m, 'mipmap', true),
    );
  }

  static String _formatFloat(double value) {
    if (value == value.roundToDouble()) return value.toInt().toString();
    var text = value.toStringAsFixed(2);
    while (text.endsWith('0')) {
      text = text.substring(0, text.length - 1);
    }
    return text.endsWith('.') ? text.substring(0, text.length - 1) : text;
  }

  Map<String, String> toIniMap() {
    return <String, String>{
      'Renderer': renderer.iniValue.toString(),
      'GSSplitChoice': gsSplitChoice.toString(),
      'SynchronousMTGS': synchronousMtgs ? 'true' : 'false',
      'VsyncEnable': vsyncEnable ? 'true' : 'false',
      'DisableMailboxPresentation':
          disableMailboxPresentation ? 'true' : 'false',
      'VsyncQueueSize': vsyncQueueSize.toString(),
      'SkipDuplicateFrames': skipDuplicateFrames ? 'true' : 'false',
      'SyncToHostRefreshRate': syncToHostRefreshRate ? 'true' : 'false',
      'upscale_multiplier': _formatFloat(upscaleMultiplier),
      'ExtendedUpscalingMultipliers':
          extendedUpscalingMultipliers ? 'true' : 'false',
      'Upscaler': upscaler.toString(),
      'MetalFXQuality': metalFXQuality.toString(),
      'TextureUpscale': textureUpscale.toString(),
      'IntegerScaling': integerScaling ? 'true' : 'false',
      'TrimUpscaledEdges': trimUpscaledEdges ? 'true' : 'false',
      'filter': filter.toString(),
      'TriFilter': triFilter.toString(),
      'MaxAnisotropy': maxAnisotropy.toString(),
      'hw_mipmap': hwMipmap ? 'true' : 'false',
      'fxaa': fxaa ? 'true' : 'false',
      'CASMode': casMode.toString(),
      'CASSharpness': casSharpness.toString(),
      'FSRSharpness': fsrSharpness.toString(),
      'SGSRSharpness': sgsrSharpness.toString(),
      'TVShader': tvShader.toString(),
      'accurate_blending_unit': accurateBlendingUnit.toString(),
      'dithering_ps2': ditheringPs2.toString(),
      'HWAccurateAlphaTest': hwAccurateAlphaTest ? 'true' : 'false',
      'HWAA1': hwAa1 ? 'true' : 'false',
      'HWDownloadMode': hwDownloadMode.toString(),
      'texture_preloading': texturePreloading.toString(),
      'HWSpinGPUForReadbacks': hwSpinGpuForReadbacks ? 'true' : 'false',
      'HWSpinCPUForReadbacks': hwSpinCpuForReadbacks ? 'true' : 'false',
      'DisableShaderCache': disableShaderCache ? 'true' : 'false',
      'PrecompilePipelines': precompilePipelines ? 'true' : 'false',
      'DisableFramebufferFetch': disableFramebufferFetch ? 'true' : 'false',
      'CoalesceRenderPasses': coalesceRenderPasses ? 'true' : 'false',
      'DisableVertexShaderExpand':
          disableVertexShaderExpand ? 'true' : 'false',
      'HWROV': hwRov ? 'true' : 'false',
      'HWROVBarriersVK': hwRovBarriersVk ? 'true' : 'false',
      'OverrideTextureBarriers': overrideTextureBarriers.toString(),
      'DepthFeedbackMode': depthFeedbackMode.toString(),
      'AspectRatio': aspectRatio,
      'FMVAspectRatioSwitch': fmvAspectRatioSwitch,
      'DisplayRotation': displayRotation,
      'deinterlace_mode': deinterlaceMode.toString(),
      'linear_present_mode': linearPresentMode.toString(),
      'pcrtc_offsets': pcrtcOffsets ? 'true' : 'false',
      'pcrtc_overscan': pcrtcOverscan ? 'true' : 'false',
      'pcrtc_antiblur': pcrtcAntiblur ? 'true' : 'false',
      'disable_interlace_offset': disableInterlaceOffset ? 'true' : 'false',
      'movie_comb_deinterlace': movieCombDeinterlace ? 'true' : 'false',
      'ShadeBoost': shadeBoost ? 'true' : 'false',
      'ShadeBoost_Brightness': shadeBoostBrightness.toString(),
      'ShadeBoost_Contrast': shadeBoostContrast.toString(),
      'ShadeBoost_Saturation': shadeBoostSaturation.toString(),
      'ShadeBoost_Gamma': shadeBoostGamma.toString(),
      'UserHacks_HalfPixelOffset': halfPixelOffset.toString(),
      'UserHacks_round_sprite_offset': roundSpriteOffset.toString(),
      'UserHacks_TextureInsideRt': textureInsideRt.toString(),
      'UserHacks_Limit24BitDepth': limit24BitDepth.toString(),
      'UserHacks_native_scaling': nativeScaling.toString(),
      'UserHacks_CPUCLUTRender': cpuClutRender.toString(),
      'UserHacks_GPUTargetCLUTMode': gpuTargetClutMode.toString(),
      'UserHacks_BilinearHack': bilinearHack.toString(),
      'UserHacks_CPUSpriteRenderBW': cpuSpriteRenderBw.toString(),
      'UserHacks_CPUSpriteRenderLevel': cpuSpriteRenderLevel.toString(),
      'UserHacks_TCOffsetX': tcOffsetX.toString(),
      'UserHacks_TCOffsetY': tcOffsetY.toString(),
      'UserHacks_SkipDraw_Start': skipDrawStart.toString(),
      'UserHacks_SkipDraw_End': skipDrawEnd.toString(),
      'UserHacks_AutoFlushLevel': autoFlushLevel.toString(),
      'extrathreads': extraThreads.toString(),
      'autoflush_sw': autoFlushSw ? 'true' : 'false',
      'mipmap': swMipmap ? 'true' : 'false',
    };
  }
}

/// Lossless reader/writer for `Documents/ARMSX2/inis/PCSX2.ini` `[EmuCore/GS]`.
///
/// Only the whitelisted GS keys managed by [Armsx2GraphicsSettings] are updated;
/// all other sections, comments and engine keys remain untouched.
class Armsx2SettingsService {
  Armsx2SettingsService._();

  static const String gsSection = 'EmuCore/GS';

  static Future<File> iniFile({Directory? rootOverride}) async {
    final root = rootOverride ?? await Armsx2InternalService.rootDirectory();
    return File(path.join(root.path, 'inis', 'PCSX2.ini'));
  }

  static Future<Armsx2GraphicsAvailability> availability() async {
    if (!Platform.isIOS) return Armsx2GraphicsAvailability.unknown;
    try {
      final raw = await Armsx2InternalBridge.graphicsAvailability();
      if (raw.isEmpty) return Armsx2GraphicsAvailability.unknown;
      return Armsx2GraphicsAvailability.fromMap(raw);
    } catch (_) {
      return Armsx2GraphicsAvailability.unknown;
    }
  }

  static Future<Armsx2GraphicsSettings> load({Directory? rootOverride}) async {
    try {
      final file = await iniFile(rootOverride: rootOverride);
      if (!await file.exists()) return Armsx2GraphicsSettings.defaults;
      final content = await file.readAsString();
      return Armsx2GraphicsSettings.fromIniMap(
        parseSection(content, gsSection),
      );
    } catch (_) {
      return Armsx2GraphicsSettings.defaults;
    }
  }

  static Future<void> _saveQueue = Future<void>.value();

  static Future<void> save(
    Armsx2GraphicsSettings settings, {
    Directory? rootOverride,
  }) {
    final op = _saveQueue.then(
      (_) => _writeIni(settings, rootOverride: rootOverride),
    );
    _saveQueue = op.catchError((Object _) {});
    return op;
  }

  static Future<void> _writeIni(
    Armsx2GraphicsSettings settings, {
    Directory? rootOverride,
  }) async {
    final file = await iniFile(rootOverride: rootOverride);
    await file.parent.create(recursive: true);
    final existing = await file.exists() ? await file.readAsString() : '';
    final updated = mergeSection(existing, gsSection, settings.toIniMap());
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(updated, flush: true);
    await tmp.rename(file.path);
  }

  static Future<Armsx2GraphicsSettings> resetToDefaults({
    Directory? rootOverride,
  }) async {
    await save(Armsx2GraphicsSettings.defaults, rootOverride: rootOverride);
    return Armsx2GraphicsSettings.defaults;
  }

  static Map<String, String> parseSection(String content, String sectionName) {
    final result = <String, String>{};
    String? current;
    for (final rawLine in content.split(RegExp(r'\r?\n'))) {
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#') || trimmed.startsWith(';')) {
        continue;
      }
      if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
        current = trimmed.substring(1, trimmed.length - 1).trim();
        continue;
      }
      if (current != sectionName) continue;
      final eq = rawLine.indexOf('=');
      if (eq <= 0) continue;
      final key = rawLine.substring(0, eq).trim();
      final value = rawLine.substring(eq + 1).trim();
      if (key.isNotEmpty) result[key] = value;
    }
    return result;
  }

  static String mergeSection(
    String existingContent,
    String sectionName,
    Map<String, String> values,
  ) {
    final lines = existingContent.isEmpty
        ? <String>[]
        : existingContent.split(RegExp(r'\r?\n'));
    // Strip one trailing empty split artifact so we re-add a single final LF.
    if (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }

    final remaining = Map<String, String>.from(values);
    final out = <String>[];
    var inTarget = false;
    var sawTarget = false;

    void flushRemaining() {
      if (remaining.isEmpty) return;
      for (final entry in remaining.entries) {
        out.add('${entry.key} = ${entry.value}');
      }
      remaining.clear();
    }

    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
        if (inTarget) {
          flushRemaining();
        }
        final header = trimmed.substring(1, trimmed.length - 1).trim();
        inTarget = header == sectionName;
        if (inTarget) sawTarget = true;
        out.add(line);
        continue;
      }

      if (inTarget &&
          trimmed.isNotEmpty &&
          !trimmed.startsWith('#') &&
          !trimmed.startsWith(';')) {
        final eq = line.indexOf('=');
        if (eq > 0) {
          final key = line.substring(0, eq).trim();
          if (remaining.containsKey(key)) {
            out.add('$key = ${remaining.remove(key)}');
            continue;
          }
        }
      }

      out.add(line);
    }

    if (inTarget) {
      flushRemaining();
    } else if (!sawTarget) {
      if (out.isNotEmpty && out.last.trim().isNotEmpty) {
        out.add('');
      }
      out.add('[$sectionName]');
      flushRemaining();
    }

    return '${out.join('\n')}\n';
  }
}
