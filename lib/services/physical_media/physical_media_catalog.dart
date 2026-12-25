import 'dart:ui' show Color, Offset;

import 'package:flutter/foundation.dart';

/// Original physical medium family carried by a game release.
enum PhysicalMediumKind {
  cartridge,
  gameCard,
  cd,
  dvd,
  miniDvd,
  gdRom,
  bluRay,
  umd,
  huCard,
  floppyDisk,
  cassette,
  arcadeBoard,
  digital,
}

extension PhysicalMediumKindInfo on PhysicalMediumKind {
  bool get isOpticalDisc =>
      this == PhysicalMediumKind.cd ||
      this == PhysicalMediumKind.dvd ||
      this == PhysicalMediumKind.miniDvd ||
      this == PhysicalMediumKind.gdRom ||
      this == PhysicalMediumKind.bluRay;

  bool get isOpticalOrUmd => isOpticalDisc || this == PhysicalMediumKind.umd;

  bool get isCartridgeOrCard =>
      this == PhysicalMediumKind.cartridge ||
      this == PhysicalMediumKind.gameCard ||
      this == PhysicalMediumKind.huCard;

  String get shortBadge => switch (this) {
        PhysicalMediumKind.cartridge => 'CART',
        PhysicalMediumKind.gameCard => 'CARD',
        PhysicalMediumKind.cd => 'CD-ROM',
        PhysicalMediumKind.dvd => 'DVD',
        PhysicalMediumKind.miniDvd => 'MINI-DVD',
        PhysicalMediumKind.gdRom => 'GD-ROM',
        PhysicalMediumKind.bluRay => 'BD-ROM',
        PhysicalMediumKind.umd => 'UMD',
        PhysicalMediumKind.huCard => 'HUCARD',
        PhysicalMediumKind.floppyDisk => 'DISK',
        PhysicalMediumKind.cassette => 'TAPE',
        PhysicalMediumKind.arcadeBoard => 'ARCADE',
        PhysicalMediumKind.digital => 'DIGITAL',
      };
}

/// Real mechanical gesture used by a console to load a physical medium, or
/// digital activation for digital-only releases.
enum ConsoleLoadMechanism {
  /// Vertical insertion through spring-loaded top flaps (N64, SNES, MD, Neo Geo…).
  topCartridgeSlot,

  /// Front bay opens, cartridge slides horizontally and drops down onto ZIF pins (NES).
  frontLoaderDrop,

  /// Cartridge slides cleanly into the rear/top slot of a handheld (GB, GBC, GBA, GG…).
  rearHandheldSlot,

  /// Game card slides into a top/side hinged card slot (Switch, Switch 2, 3DS, DS, Vita).
  topCardSlot,

  /// Top circular/square disc lid lifts open, disc seats on spindle, lid snaps closed
  /// (GameCube, PS1, Dreamcast, Saturn, Mega-CD, PCE-CD, Neo Geo CD, Jaguar CD).
  topDiscLid,

  /// Motorized optical tray slides out, disc seats in recess, tray retracts
  /// (PS2, Xbox, Xbox 360, 3DO, CD-i, PC-FX).
  motorizedTray,

  /// Illuminated slot-in optical feed pulls disc straight inside (Wii, Wii U, PS3).
  slotInDrive,

  /// Rear hinged UMD door swings open, UMD slides into metal cradle, door latches (PSP).
  umdRearDoor,

  /// Thin credit-card HuCard slides horizontally into front narrow bevel (PCE / TG-16).
  frontHuCardSlide,

  /// Floppy / Quick Disk slides into metallic shutter bay (FDS, Amiga, Atari ST, PC-98…).
  floppyDriveSlot,

  /// Cassette deck lid opens, magnetic tape drops in, lid clicks shut (ZX Spectrum…).
  cassetteDeck,

  /// Arcade ROM board / JAMMA PCB seats onto edge connector and cabinet powers up.
  arcadeBoardBoot,

  /// Dedicated digital-only transition: translucent prism/badge locks into console core.
  digitalActivation,
}

/// Role of a moving mechanical part on a console (adapted from Cartouche's
/// `docs/adding-a-console.md` `ConsolePart.Role`).
enum ConsolePartRole {
  opening,
  flap,
  lid,
  tray,
  door,
  powerButton,
  powerLed,
  spindle,
  ejectButton,
}

/// Motion kind for a [ConsoleMovingPart].
enum ConsolePartMotion {
  rotate,
  slide,
  press,
  glow,
  spin,
}

/// Declarative definition of one moving mechanical part on a console.
@immutable
class ConsoleMovingPart {
  const ConsoleMovingPart({
    required this.id,
    required this.role,
    required this.motion,
    this.restValue = 0.0,
    this.activeValue = 1.0,
    this.hingePivot = const Offset(0.5, 0.5),
  });

  final String id;
  final ConsolePartRole role;
  final ConsolePartMotion motion;
  final double restValue;
  final double activeValue;
  final Offset hingePivot;
}

/// Easing family for a [LaunchAnimationStep] (adapted from Cartouche's
/// `docs/adding-a-launch-animation.md`).
enum LaunchStepCurve {
  linear,
  easeIn,
  easeOut,
  easeInOut,
  snapOut,
}

/// One step of a console's declarative launch sequence (`launch.json` pattern).
@immutable
class LaunchAnimationStep {
  const LaunchAnimationStep({
    required this.name,
    required this.durationMs,
    this.holdMs = 0,
    this.curve = LaunchStepCurve.easeInOut,
    this.partStates = const <String, double>{},
    this.mediumVisible = true,
    this.mediumInsertion = 0.0,
    this.mediumOffset = Offset.zero,
    this.mediumTiltX = 0.0,
    this.mediumTiltY = 0.0,
    this.mediumSpinTurns = 0.0,
    this.powerLedIntensity = 0.0,
    this.requiresClearance = false,
  });

  final String name;
  final int durationMs;
  final int holdMs;
  final LaunchStepCurve curve;

  /// Target normalized state (`0.0` rest .. `1.0` open/active) per moving part id.
  final Map<String, double> partStates;

  /// Whether the physical medium is visible during this step.
  final bool mediumVisible;

  /// Insertion progress (`0.0` hovering outside, `1.0` fully seated in slot/tray).
  final double mediumInsertion;

  /// Relative positional shift `(dx, dy)` in normalized stage coordinates.
  final Offset mediumOffset;

  /// Perspective pitch/yaw hints in radians.
  final double mediumTiltX;
  final double mediumTiltY;

  /// Cumulative disc spin turns during this step.
  final double mediumSpinTurns;

  /// Console power LED brightness (`0.0` off .. `1.0` powered).
  final double powerLedIntensity;

  /// Invariant from Cartouche `docs/adding-a-launch-animation.md`: when true,
  /// the opening part (lid/flap/door/tray) must already be open before the
  /// medium enters the clearance volume.
  final bool requiresClearance;

  int get totalMs => durationMs + holdMs;
}

/// Procedural silhouette and material specification of a physical medium.
/// Every model here is 100% original RewindBox geometry (GPL-3.0-or-later),
/// avoiding any non-reusable third-party 3D asset (explicitly replacing
/// Cartouche's non-reusable `app/carousel/media/n64_cart/`).
@immutable
class MediumShapeSpec {
  const MediumShapeSpec({
    required this.shapeId,
    required this.widthMm,
    required this.heightMm,
    required this.thicknessMm,
    required this.cornerRadiusMm,
    required this.bodyColor,
    required this.accentColor,
    this.dataSurfaceColor = const Color(0xFFD6DAE2),
    this.labelRect = const (0.12, 0.14, 0.76, 0.64),
    this.cutCorner = false,
    this.topArch = false,
    this.rightLockTab = false,
    this.gripRidges = 0,
    this.dualRingGdRom = false,
    this.showConnectorPins = false,
    this.discDiameterRatio = 1.0,
    this.replacesNonReusableReference = false,
  });

  final String shapeId;
  final double widthMm;
  final double heightMm;
  final double thicknessMm;
  final double cornerRadiusMm;
  final Color bodyColor;
  final Color accentColor;
  final Color dataSurfaceColor;

  /// Label cavity `(left, top, width, height)` in normalized medium coordinates.
  final (double, double, double, double) labelRect;

  /// Classic Game Boy / GBC upper-right notched corner.
  final bool cutCorner;

  /// Arched top shoulder (N64 Game Pak, SFC/PAL SNES, Mega Drive).
  final bool topArch;

  /// Asymmetrical top-right physical lock tab (Nintendo 3DS Game Card).
  final bool rightLockTab;

  /// Tactile molded grip lines on the cartridge shell.
  final int gripRidges;

  /// Sega Dreamcast / Naomi GD-ROM dual-density ring separation band.
  final bool dualRingGdRom;

  /// Visible edge connector fingers (HuCard / Arcade JAMMA PCB).
  final bool showConnectorPins;

  /// Relative optical disc scale (`1.0` = 120 mm, `0.67` = 80 mm GameCube mini-DVD).
  final double discDiameterRatio;

  /// Marks models explicitly authored from scratch for RewindBox to replace a
  /// non-reusable reference in Cartouche (e.g. `n64_cart`).
  final bool replacesNonReusableReference;

  double get aspectRatio => heightMm <= 0 ? 1.0 : widthMm / heightMm;

  MediumShapeSpec copyWith({
    String? shapeId,
    Color? bodyColor,
    Color? accentColor,
    Color? dataSurfaceColor,
    bool? topArch,
    bool? dualRingGdRom,
    double? discDiameterRatio,
  }) =>
      MediumShapeSpec(
        shapeId: shapeId ?? this.shapeId,
        widthMm: widthMm,
        heightMm: heightMm,
        thicknessMm: thicknessMm,
        cornerRadiusMm: cornerRadiusMm,
        bodyColor: bodyColor ?? this.bodyColor,
        accentColor: accentColor ?? this.accentColor,
        dataSurfaceColor: dataSurfaceColor ?? this.dataSurfaceColor,
        labelRect: labelRect,
        cutCorner: cutCorner,
        topArch: topArch ?? this.topArch,
        rightLockTab: rightLockTab,
        gripRidges: gripRidges,
        dualRingGdRom: dualRingGdRom ?? this.dualRingGdRom,
        showConnectorPins: showConnectorPins,
        discDiameterRatio: discDiameterRatio ?? this.discDiameterRatio,
        replacesNonReusableReference: replacesNonReusableReference,
      );
}

/// Reusable declarative configuration for one console: its default and
/// supported physical media, insertion point, moving parts, and launch steps.
@immutable
class ConsoleLaunchProfile {
  const ConsoleLaunchProfile({
    required this.id,
    required this.displayName,
    required this.manufacturer,
    required this.inCartouche,
    required this.defaultMedium,
    required this.supportedMedia,
    required this.mediumShape,
    required this.loadMechanism,
    required this.mechanismSummaryFr,
    required this.mechanismSummaryEn,
    required this.consoleBodyColor,
    required this.consoleTrimColor,
    required this.consoleAccentColor,
    required this.powerLedColor,
    this.consoleAspectRatio = 1.45,
    this.insertionPoint = const Offset(0.5, 0.36),
    required this.movingParts,
    required this.launchSteps,
    this.aliases = const <String>[],
    this.cartoucheAnimated = false,
  });

  final String id;
  final List<String> aliases;
  final String displayName;
  final String manufacturer;

  /// True for the 19 consoles listed in Cartouche's README; false for consoles
  /// supported by RewindBox that are absent from Cartouche.
  final bool inCartouche;

  /// True for the 18 consoles that currently have a launch animation in
  /// Cartouche (PS Vita is listed as "coming soon" in Cartouche).
  final bool cartoucheAnimated;

  final PhysicalMediumKind defaultMedium;
  final Set<PhysicalMediumKind> supportedMedia;
  final MediumShapeSpec mediumShape;
  final ConsoleLoadMechanism loadMechanism;
  final String mechanismSummaryFr;
  final String mechanismSummaryEn;

  final Color consoleBodyColor;
  final Color consoleTrimColor;
  final Color consoleAccentColor;
  final Color powerLedColor;
  final double consoleAspectRatio;

  /// Target insertion / seat coordinates in normalized console space `(0..1, 0..1)`.
  final Offset insertionPoint;

  /// Mechanical pieces driven by [launchSteps].
  final List<ConsoleMovingPart> movingParts;

  /// Full launch sequence for physical media.
  final List<LaunchAnimationStep> launchSteps;

  /// Short, calm transition used when "Reduce Motion" is enabled.
  List<LaunchAnimationStep> get reducedMotionSteps => const [
        LaunchAnimationStep(
          name: 'reduced_seat',
          durationMs: 220,
          holdMs: 40,
          curve: LaunchStepCurve.easeOut,
          partStates: {'power_led': 1.0},
          mediumVisible: true,
          mediumInsertion: 0.72,
          powerLedIntensity: 1.0,
        ),
      ];

  /// Dedicated transition for digital-only editions (eShop, PSN, XBLA, PICO-8…).
  List<LaunchAnimationStep> get digitalSteps => const [
        LaunchAnimationStep(
          name: 'digital_materialize',
          durationMs: 260,
          curve: LaunchStepCurve.easeOut,
          partStates: {'power_led': 0.4},
          mediumVisible: true,
          mediumInsertion: 0.25,
          mediumOffset: Offset(0, -0.08),
          powerLedIntensity: 0.4,
        ),
        LaunchAnimationStep(
          name: 'digital_verify_lock',
          durationMs: 360,
          holdMs: 80,
          curve: LaunchStepCurve.snapOut,
          partStates: {'power_led': 1.0},
          mediumVisible: true,
          mediumInsertion: 1.0,
          mediumOffset: Offset.zero,
          powerLedIntensity: 1.0,
        ),
      ];

  /// Effective steps for the requested launch mode.
  List<LaunchAnimationStep> stepsFor({
    required bool reducedMotion,
    required bool isDigitalOnly,
  }) {
    if (reducedMotion) return reducedMotionSteps;
    if (isDigitalOnly || defaultMedium == PhysicalMediumKind.digital) {
      return digitalSteps;
    }
    return launchSteps;
  }

  /// Total duration of the chosen sequence in milliseconds.
  int totalDurationMs({
    required bool reducedMotion,
    required bool isDigitalOnly,
  }) =>
      stepsFor(reducedMotion: reducedMotion, isDigitalOnly: isDigitalOnly)
          .fold<int>(0, (sum, step) => sum + step.totalMs);
}

/// Reusable physical media & console launch database covering every platform
/// supported by RewindBox (all 19 Cartouche consoles plus every console absent
/// from Cartouche, including Switch 2, PS3, 3DS, Wii U, Saturn, PC Engine,
/// Neo Geo, WonderSwan, Atari, Arcade, Home Computers and Digital-only systems).
abstract final class PhysicalMediaCatalog {
  // ---------------------------------------------------------------------------
  // Reusable original procedural medium shapes (GPL-3.0-or-later)
  // ---------------------------------------------------------------------------

  /// Original RewindBox procedural N64 Game Pak geometry — explicitly replaces
  /// Cartouche's non-reusable `app/carousel/media/n64_cart/` (Devin Sidell).
  static const MediumShapeSpec shapeN64Cart = MediumShapeSpec(
    shapeId: 'n64_rewindbox_original',
    widthMm: 117,
    heightMm: 79,
    thicknessMm: 18,
    cornerRadiusMm: 11,
    bodyColor: Color(0xFF7B8087),
    accentColor: Color(0xFF2B6CB0),
    labelRect: (0.19, 0.20, 0.62, 0.56),
    topArch: true,
    gripRidges: 3,
    replacesNonReusableReference: true,
  );

  static const MediumShapeSpec shapeNesCart = MediumShapeSpec(
    shapeId: 'nes_cart',
    widthMm: 120,
    heightMm: 133,
    thicknessMm: 20,
    cornerRadiusMm: 3,
    bodyColor: Color(0xFF8C9096),
    accentColor: Color(0xFFC53030),
    labelRect: (0.28, 0.08, 0.56, 0.68),
    gripRidges: 5,
  );

  static const MediumShapeSpec shapeFamicomCart = MediumShapeSpec(
    shapeId: 'famicom_cart',
    widthMm: 109,
    heightMm: 70,
    thicknessMm: 18,
    cornerRadiusMm: 4,
    bodyColor: Color(0xFFD64541),
    accentColor: Color(0xFFE5C158),
    labelRect: (0.10, 0.14, 0.80, 0.68),
    gripRidges: 2,
  );

  static const MediumShapeSpec shapeSnesCartPal = MediumShapeSpec(
    shapeId: 'snes_pal_sfc_cart',
    widthMm: 127,
    heightMm: 86,
    thicknessMm: 20,
    cornerRadiusMm: 10,
    bodyColor: Color(0xFFB7BBC2),
    accentColor: Color(0xFF4F5BD5),
    labelRect: (0.18, 0.16, 0.64, 0.54),
    topArch: true,
    gripRidges: 2,
  );

  static const MediumShapeSpec shapeSnesCartUs = MediumShapeSpec(
    shapeId: 'snes_us_cart',
    widthMm: 134,
    heightMm: 86,
    thicknessMm: 20,
    cornerRadiusMm: 4,
    bodyColor: Color(0xFFA9AEB6),
    accentColor: Color(0xFF6B53B8),
    labelRect: (0.16, 0.14, 0.68, 0.58),
    topArch: false,
    gripRidges: 2,
  );

  static const MediumShapeSpec shapeGbCart = MediumShapeSpec(
    shapeId: 'gb_cart',
    widthMm: 57,
    heightMm: 65,
    thicknessMm: 8,
    cornerRadiusMm: 3,
    bodyColor: Color(0xFF9EA2A8),
    accentColor: Color(0xFF3E4C6B),
    labelRect: (0.12, 0.28, 0.76, 0.56),
    cutCorner: true,
    gripRidges: 3,
  );

  static const MediumShapeSpec shapeGbcCart = MediumShapeSpec(
    shapeId: 'gbc_cart',
    widthMm: 57,
    heightMm: 65,
    thicknessMm: 8,
    cornerRadiusMm: 3,
    bodyColor: Color(0xFF5D6A8A),
    accentColor: Color(0xFF66C7B4),
    labelRect: (0.12, 0.28, 0.76, 0.56),
    topArch: true,
    gripRidges: 3,
  );

  static const MediumShapeSpec shapeGbaCart = MediumShapeSpec(
    shapeId: 'gba_cart',
    widthMm: 60,
    heightMm: 35,
    thicknessMm: 9.5,
    cornerRadiusMm: 4,
    bodyColor: Color(0xFF4D525C),
    accentColor: Color(0xFF6E5CE6),
    labelRect: (0.13, 0.24, 0.74, 0.62),
    topArch: true,
    gripRidges: 2,
  );

  static const MediumShapeSpec shapeDsCard = MediumShapeSpec(
    shapeId: 'nds_card',
    widthMm: 33,
    heightMm: 35,
    thicknessMm: 3.8,
    cornerRadiusMm: 1.8,
    bodyColor: Color(0xFF3A3D44),
    accentColor: Color(0xFF94A3B8),
    labelRect: (0.10, 0.14, 0.80, 0.70),
  );

  static const MediumShapeSpec shape3dsCard = MediumShapeSpec(
    shapeId: 'n3ds_card',
    widthMm: 35,
    heightMm: 35,
    thicknessMm: 3.8,
    cornerRadiusMm: 1.8,
    bodyColor: Color(0xFFE6E8EC),
    accentColor: Color(0xFFD93848),
    labelRect: (0.10, 0.15, 0.78, 0.69),
    rightLockTab: true,
  );

  static const MediumShapeSpec shapeSwitchCard = MediumShapeSpec(
    shapeId: 'switch_card',
    widthMm: 21.5,
    heightMm: 31,
    thicknessMm: 3.4,
    cornerRadiusMm: 1.4,
    bodyColor: Color(0xFF2C2F36),
    accentColor: Color(0xFFE60012),
    labelRect: (0.10, 0.18, 0.80, 0.68),
  );

  static const MediumShapeSpec shapeSwitch2Card = MediumShapeSpec(
    shapeId: 'switch2_card',
    widthMm: 21.5,
    heightMm: 31,
    thicknessMm: 3.4,
    cornerRadiusMm: 1.4,
    bodyColor: Color(0xFFC91C2B),
    accentColor: Color(0xFFFF4D5A),
    labelRect: (0.10, 0.18, 0.80, 0.68),
  );

  static const MediumShapeSpec shapeVitaCard = MediumShapeSpec(
    shapeId: 'vita_card',
    widthMm: 22,
    heightMm: 30,
    thicknessMm: 2,
    cornerRadiusMm: 2.2,
    bodyColor: Color(0xFF242830),
    accentColor: Color(0xFF2B7FFF),
    labelRect: (0.10, 0.16, 0.80, 0.70),
  );

  static const MediumShapeSpec shapeMegaDriveCart = MediumShapeSpec(
    shapeId: 'md_cart',
    widthMm: 109,
    heightMm: 69,
    thicknessMm: 17,
    cornerRadiusMm: 8,
    bodyColor: Color(0xFF23262C),
    accentColor: Color(0xFF2E7CE6),
    labelRect: (0.13, 0.14, 0.74, 0.62),
    topArch: true,
    gripRidges: 2,
  );

  static const MediumShapeSpec shapeMasterSystemCart = MediumShapeSpec(
    shapeId: 'sms_cart',
    widthMm: 108,
    heightMm: 70,
    thicknessMm: 16,
    cornerRadiusMm: 3,
    bodyColor: Color(0xFF222429),
    accentColor: Color(0xFFE53E3E),
    labelRect: (0.12, 0.12, 0.76, 0.62),
    gripRidges: 2,
  );

  static const MediumShapeSpec shapeGameGearCart = MediumShapeSpec(
    shapeId: 'gg_cart',
    widthMm: 68,
    heightMm: 66,
    thicknessMm: 12,
    cornerRadiusMm: 6,
    bodyColor: Color(0xFF2D313A),
    accentColor: Color(0xFF38A169),
    labelRect: (0.14, 0.18, 0.72, 0.56),
    topArch: true,
    gripRidges: 2,
  );

  static const MediumShapeSpec shape32xCart = MediumShapeSpec(
    shapeId: 'sega32x_cart',
    widthMm: 112,
    heightMm: 78,
    thicknessMm: 19,
    cornerRadiusMm: 9,
    bodyColor: Color(0xFF1F2229),
    accentColor: Color(0xFFF6AD55),
    labelRect: (0.14, 0.15, 0.72, 0.58),
    topArch: true,
    gripRidges: 3,
  );

  static const MediumShapeSpec shapeNeoGeoCart = MediumShapeSpec(
    shapeId: 'neogeo_aes_cart',
    widthMm: 145,
    heightMm: 190,
    thicknessMm: 30,
    cornerRadiusMm: 5,
    bodyColor: Color(0xFF1A1C21),
    accentColor: Color(0xFFD69E2E),
    labelRect: (0.12, 0.12, 0.76, 0.68),
    gripRidges: 4,
  );

  static const MediumShapeSpec shapeAtariCart = MediumShapeSpec(
    shapeId: 'atari_cart',
    widthMm: 82,
    heightMm: 96,
    thicknessMm: 19,
    cornerRadiusMm: 3,
    bodyColor: Color(0xFF202226),
    accentColor: Color(0xFFDD6B20),
    labelRect: (0.14, 0.12, 0.72, 0.66),
    gripRidges: 3,
  );

  static const MediumShapeSpec shapeHandheldGenericCart = MediumShapeSpec(
    shapeId: 'handheld_cart',
    widthMm: 58,
    heightMm: 56,
    thicknessMm: 9,
    cornerRadiusMm: 4,
    bodyColor: Color(0xFF3D424D),
    accentColor: Color(0xFF63B3ED),
    labelRect: (0.13, 0.18, 0.74, 0.60),
    gripRidges: 2,
  );

  static const MediumShapeSpec shapeHuCard = MediumShapeSpec(
    shapeId: 'pce_hucard',
    widthMm: 54,
    heightMm: 85,
    thicknessMm: 2.4,
    cornerRadiusMm: 3,
    bodyColor: Color(0xFFF1F2F6),
    accentColor: Color(0xFFE53E3E),
    labelRect: (0.09, 0.08, 0.82, 0.62),
    showConnectorPins: true,
  );

  static const MediumShapeSpec shapePs1Cd = MediumShapeSpec(
    shapeId: 'ps1_black_cd',
    widthMm: 120,
    heightMm: 120,
    thicknessMm: 1.2,
    cornerRadiusMm: 60,
    bodyColor: Color(0xFF15171D),
    accentColor: Color(0xFF4299E1),
    dataSurfaceColor: Color(0xFF111319),
  );

  static const MediumShapeSpec shapePs2CdBlue = MediumShapeSpec(
    shapeId: 'ps2_blue_cd',
    widthMm: 120,
    heightMm: 120,
    thicknessMm: 1.2,
    cornerRadiusMm: 60,
    bodyColor: Color(0xFF1E40AF),
    accentColor: Color(0xFF60A5FA),
    dataSurfaceColor: Color(0xFF1D4ED8),
  );

  static const MediumShapeSpec shapePs2Dvd = MediumShapeSpec(
    shapeId: 'ps2_silver_dvd',
    widthMm: 120,
    heightMm: 120,
    thicknessMm: 1.2,
    cornerRadiusMm: 60,
    bodyColor: Color(0xFFD5DAE3),
    accentColor: Color(0xFF2563EB),
    dataSurfaceColor: Color(0xFFD7DCE6),
  );

  static const MediumShapeSpec shapePs3BluRay = MediumShapeSpec(
    shapeId: 'ps3_bluray',
    widthMm: 120,
    heightMm: 120,
    thicknessMm: 1.2,
    cornerRadiusMm: 60,
    bodyColor: Color(0xFFCFD8E8),
    accentColor: Color(0xFF3B82F6),
    dataSurfaceColor: Color(0xFF8AA8D8),
  );

  static const MediumShapeSpec shapeGameCubeMiniDvd = MediumShapeSpec(
    shapeId: 'gc_mini_dvd',
    widthMm: 80,
    heightMm: 80,
    thicknessMm: 1.2,
    cornerRadiusMm: 40,
    bodyColor: Color(0xFFD8D7EA),
    accentColor: Color(0xFF6658D3),
    dataSurfaceColor: Color(0xFFD4D2E8),
    discDiameterRatio: 0.72,
  );

  static const MediumShapeSpec shapeWiiOptical = MediumShapeSpec(
    shapeId: 'wii_dvd',
    widthMm: 120,
    heightMm: 120,
    thicknessMm: 1.2,
    cornerRadiusMm: 60,
    bodyColor: Color(0xFFE7ECF2),
    accentColor: Color(0xFF38BDF8),
    dataSurfaceColor: Color(0xFFDCE3EC),
  );

  static const MediumShapeSpec shapeWiiUOptical = MediumShapeSpec(
    shapeId: 'wiiu_disc',
    widthMm: 120,
    heightMm: 120,
    thicknessMm: 1.2,
    cornerRadiusMm: 60,
    bodyColor: Color(0xFFE2EBF4),
    accentColor: Color(0xFF0EA5E9),
    dataSurfaceColor: Color(0xFFD0E3F3),
  );

  static const MediumShapeSpec shapeDreamcastGdRom = MediumShapeSpec(
    shapeId: 'dc_gdrom',
    widthMm: 120,
    heightMm: 120,
    thicknessMm: 1.2,
    cornerRadiusMm: 60,
    bodyColor: Color(0xFFEAE8E0),
    accentColor: Color(0xFFF97316),
    dataSurfaceColor: Color(0xFFE4E2D8),
    dualRingGdRom: true,
  );

  static const MediumShapeSpec shapeStandardCd = MediumShapeSpec(
    shapeId: 'standard_cd',
    widthMm: 120,
    heightMm: 120,
    thicknessMm: 1.2,
    cornerRadiusMm: 60,
    bodyColor: Color(0xFFD8DCE3),
    accentColor: Color(0xFF64748B),
    dataSurfaceColor: Color(0xFFD6DCE6),
  );

  static const MediumShapeSpec shapeXboxDvd = MediumShapeSpec(
    shapeId: 'xbox_dvd',
    widthMm: 120,
    heightMm: 120,
    thicknessMm: 1.2,
    cornerRadiusMm: 60,
    bodyColor: Color(0xFFD9E1DA),
    accentColor: Color(0xFF22C55E),
    dataSurfaceColor: Color(0xFFD3DFD4),
  );

  static const MediumShapeSpec shapePspUmd = MediumShapeSpec(
    shapeId: 'psp_umd_shell',
    widthMm: 65,
    heightMm: 64,
    thicknessMm: 4.2,
    cornerRadiusMm: 5.0,
    bodyColor: Color(0xFFEAF0F7),
    accentColor: Color(0xFF94A3B8),
    dataSurfaceColor: Color(0xFFCBD5E1),
  );

  static const MediumShapeSpec shapeFloppyDisk = MediumShapeSpec(
    shapeId: 'floppy_35',
    widthMm: 90,
    heightMm: 94,
    thicknessMm: 3.3,
    cornerRadiusMm: 3,
    bodyColor: Color(0xFF292C33),
    accentColor: Color(0xFF94A3B8),
    labelRect: (0.14, 0.42, 0.72, 0.50),
  );

  static const MediumShapeSpec shapeFdsQuickDisk = MediumShapeSpec(
    shapeId: 'fds_quick_disk',
    widthMm: 76,
    heightMm: 85,
    thicknessMm: 3,
    cornerRadiusMm: 4,
    bodyColor: Color(0xFFE6C235),
    accentColor: Color(0xFFB91C1C),
    labelRect: (0.16, 0.40, 0.68, 0.46),
    cutCorner: true,
  );

  static const MediumShapeSpec shapeCassette = MediumShapeSpec(
    shapeId: 'audio_cassette',
    widthMm: 100,
    heightMm: 64,
    thicknessMm: 12,
    cornerRadiusMm: 4,
    bodyColor: Color(0xFF262930),
    accentColor: Color(0xFFEF4444),
    labelRect: (0.10, 0.12, 0.80, 0.48),
  );

  static const MediumShapeSpec shapeArcadeBoard = MediumShapeSpec(
    shapeId: 'arcade_jamma_pcb',
    widthMm: 130,
    heightMm: 96,
    thicknessMm: 14,
    cornerRadiusMm: 4,
    bodyColor: Color(0xFF165B3A),
    accentColor: Color(0xFFF59E0B),
    labelRect: (0.14, 0.14, 0.72, 0.56),
    showConnectorPins: true,
  );

  static const MediumShapeSpec shapeDigitalBadge = MediumShapeSpec(
    shapeId: 'digital_edition_module',
    widthMm: 86,
    heightMm: 86,
    thicknessMm: 6,
    cornerRadiusMm: 18,
    bodyColor: Color(0xFF1E293B),
    accentColor: Color(0xFF38BDF8),
    labelRect: (0.14, 0.18, 0.72, 0.64),
  );

  // ---------------------------------------------------------------------------
  // Reusable declarative launch sequences by real hardware mechanism
  // (Strictly enforces Cartouche's clearance invariant: opening precedes entry)
  // ---------------------------------------------------------------------------

  static const List<ConsoleMovingPart> _partsTopCartSlot = [
    ConsoleMovingPart(
      id: 'flap_left',
      role: ConsolePartRole.flap,
      motion: ConsolePartMotion.rotate,
      hingePivot: Offset(0.32, 0.42),
    ),
    ConsoleMovingPart(
      id: 'flap_right',
      role: ConsolePartRole.flap,
      motion: ConsolePartMotion.rotate,
      hingePivot: Offset(0.68, 0.42),
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsTopCartSlot = [
    LaunchAnimationStep(
      name: 'align_and_open_flaps',
      durationMs: 220,
      curve: LaunchStepCurve.easeOut,
      partStates: {'flap_left': 1.0, 'flap_right': 1.0, 'power_led': 0.0},
      mediumVisible: true,
      mediumInsertion: 0.12,
      mediumOffset: Offset(0, -0.34),
    ),
    LaunchAnimationStep(
      name: 'insert_cartridge',
      durationMs: 360,
      holdMs: 40,
      curve: LaunchStepCurve.snapOut,
      partStates: {'flap_left': 1.0, 'flap_right': 1.0, 'power_led': 0.35},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      powerLedIntensity: 0.35,
      requiresClearance: true,
    ),
    LaunchAnimationStep(
      name: 'power_on',
      durationMs: 220,
      curve: LaunchStepCurve.easeOut,
      partStates: {'flap_left': 1.0, 'flap_right': 1.0, 'power_led': 1.0},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      powerLedIntensity: 1.0,
    ),
  ];

  static const List<ConsoleMovingPart> _partsNesFrontLoader = [
    ConsoleMovingPart(
      id: 'door',
      role: ConsolePartRole.door,
      motion: ConsolePartMotion.rotate,
      hingePivot: Offset(0.5, 0.28),
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsNesFrontLoader = [
    LaunchAnimationStep(
      name: 'open_front_door',
      durationMs: 240,
      curve: LaunchStepCurve.easeOut,
      partStates: {'door': 1.0, 'power_led': 0.0},
      mediumVisible: true,
      mediumInsertion: 0.05,
      mediumOffset: Offset(0, -0.26),
    ),
    LaunchAnimationStep(
      name: 'slide_in_horizontal',
      durationMs: 300,
      curve: LaunchStepCurve.easeInOut,
      partStates: {'door': 1.0, 'power_led': 0.0},
      mediumVisible: true,
      mediumInsertion: 0.72,
      mediumOffset: Offset(0, -0.08),
      requiresClearance: true,
    ),
    LaunchAnimationStep(
      name: 'push_down_zif',
      durationMs: 220,
      holdMs: 40,
      curve: LaunchStepCurve.snapOut,
      partStates: {'door': 1.0, 'power_led': 0.3},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      powerLedIntensity: 0.3,
      requiresClearance: true,
    ),
    LaunchAnimationStep(
      name: 'close_door_power_on',
      durationMs: 240,
      curve: LaunchStepCurve.easeOut,
      partStates: {'door': 0.0, 'power_led': 1.0},
      mediumVisible: false,
      mediumInsertion: 1.0,
      powerLedIntensity: 1.0,
    ),
  ];

  static const List<ConsoleMovingPart> _partsTopDiscLid = [
    ConsoleMovingPart(
      id: 'lid',
      role: ConsolePartRole.lid,
      motion: ConsolePartMotion.rotate,
      hingePivot: Offset(0.5, 0.18),
    ),
    ConsoleMovingPart(
      id: 'spindle',
      role: ConsolePartRole.spindle,
      motion: ConsolePartMotion.spin,
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsTopDiscLid = [
    LaunchAnimationStep(
      name: 'open_lid',
      durationMs: 260,
      curve: LaunchStepCurve.easeOut,
      partStates: {'lid': 1.0, 'spindle': 0.0, 'power_led': 0.0},
      mediumVisible: true,
      mediumInsertion: 0.05,
      mediumOffset: Offset(0, -0.34),
      mediumTiltX: 0.25,
    ),
    LaunchAnimationStep(
      name: 'seat_disc_on_spindle',
      durationMs: 340,
      holdMs: 40,
      curve: LaunchStepCurve.snapOut,
      partStates: {'lid': 1.0, 'spindle': 0.35, 'power_led': 0.2},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      mediumTiltX: 0.0,
      mediumSpinTurns: 0.35,
      powerLedIntensity: 0.2,
      requiresClearance: true,
    ),
    LaunchAnimationStep(
      name: 'close_lid_and_spin',
      durationMs: 280,
      curve: LaunchStepCurve.easeInOut,
      partStates: {'lid': 0.0, 'spindle': 1.0, 'power_led': 1.0},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumSpinTurns: 1.2,
      powerLedIntensity: 1.0,
    ),
  ];

  static const List<ConsoleMovingPart> _partsMotorizedTray = [
    ConsoleMovingPart(
      id: 'tray',
      role: ConsolePartRole.tray,
      motion: ConsolePartMotion.slide,
    ),
    ConsoleMovingPart(
      id: 'spindle',
      role: ConsolePartRole.spindle,
      motion: ConsolePartMotion.spin,
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsMotorizedTray = [
    LaunchAnimationStep(
      name: 'eject_tray',
      durationMs: 280,
      curve: LaunchStepCurve.easeOut,
      partStates: {'tray': 1.0, 'spindle': 0.0, 'power_led': 0.25},
      mediumVisible: true,
      mediumInsertion: 0.10,
      mediumOffset: Offset(0, -0.32),
      powerLedIntensity: 0.25,
    ),
    LaunchAnimationStep(
      name: 'seat_disc_in_tray',
      durationMs: 300,
      holdMs: 40,
      curve: LaunchStepCurve.snapOut,
      partStates: {'tray': 1.0, 'spindle': 0.25, 'power_led': 0.45},
      mediumVisible: true,
      mediumInsertion: 0.85,
      mediumOffset: Offset(0, 0.06),
      mediumSpinTurns: 0.2,
      powerLedIntensity: 0.45,
      requiresClearance: true,
    ),
    LaunchAnimationStep(
      name: 'retract_tray_power_on',
      durationMs: 320,
      curve: LaunchStepCurve.easeInOut,
      partStates: {'tray': 0.0, 'spindle': 1.0, 'power_led': 1.0},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      mediumSpinTurns: 1.0,
      powerLedIntensity: 1.0,
    ),
  ];

  static const List<ConsoleMovingPart> _partsSlotInDrive = [
    ConsoleMovingPart(
      id: 'opening',
      role: ConsolePartRole.opening,
      motion: ConsolePartMotion.glow,
    ),
    ConsoleMovingPart(
      id: 'spindle',
      role: ConsolePartRole.spindle,
      motion: ConsolePartMotion.spin,
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsSlotInDrive = [
    LaunchAnimationStep(
      name: 'align_at_slot',
      durationMs: 220,
      curve: LaunchStepCurve.easeOut,
      partStates: {'opening': 1.0, 'spindle': 0.0, 'power_led': 0.3},
      mediumVisible: true,
      mediumInsertion: 0.15,
      mediumOffset: Offset(0, -0.30),
      powerLedIntensity: 0.3,
    ),
    LaunchAnimationStep(
      name: 'pull_disc_into_slot',
      durationMs: 420,
      curve: LaunchStepCurve.easeInOut,
      partStates: {'opening': 1.0, 'spindle': 0.75, 'power_led': 0.85},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      mediumSpinTurns: 0.65,
      powerLedIntensity: 0.85,
      requiresClearance: true,
    ),
    LaunchAnimationStep(
      name: 'slot_ready_glow',
      durationMs: 200,
      curve: LaunchStepCurve.easeOut,
      partStates: {'opening': 0.65, 'spindle': 1.0, 'power_led': 1.0},
      mediumVisible: false,
      mediumInsertion: 1.0,
      powerLedIntensity: 1.0,
    ),
  ];

  static const List<ConsoleMovingPart> _partsUmdRearDoor = [
    ConsoleMovingPart(
      id: 'door',
      role: ConsolePartRole.door,
      motion: ConsolePartMotion.rotate,
      hingePivot: Offset(0.5, 0.78),
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsUmdRearDoor = [
    LaunchAnimationStep(
      name: 'open_umd_door',
      durationMs: 250,
      curve: LaunchStepCurve.easeOut,
      partStates: {'door': 1.0, 'power_led': 0.2},
      mediumVisible: true,
      mediumInsertion: 0.08,
      mediumOffset: Offset(0, -0.34),
      powerLedIntensity: 0.2,
    ),
    LaunchAnimationStep(
      name: 'slide_umd_shell',
      durationMs: 340,
      holdMs: 40,
      curve: LaunchStepCurve.snapOut,
      partStates: {'door': 1.0, 'power_led': 0.5},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      powerLedIntensity: 0.5,
      requiresClearance: true,
    ),
    LaunchAnimationStep(
      name: 'latch_umd_door',
      durationMs: 260,
      curve: LaunchStepCurve.easeInOut,
      partStates: {'door': 0.0, 'power_led': 1.0},
      mediumVisible: true,
      mediumInsertion: 1.0,
      powerLedIntensity: 1.0,
    ),
  ];

  static const List<ConsoleMovingPart> _partsCardSlot = [
    ConsoleMovingPart(
      id: 'flap',
      role: ConsolePartRole.flap,
      motion: ConsolePartMotion.rotate,
      hingePivot: Offset(0.68, 0.22),
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsCardSlot = [
    LaunchAnimationStep(
      name: 'lift_card_flap',
      durationMs: 200,
      curve: LaunchStepCurve.easeOut,
      partStates: {'flap': 1.0, 'power_led': 0.25},
      mediumVisible: true,
      mediumInsertion: 0.10,
      mediumOffset: Offset(0, -0.34),
      powerLedIntensity: 0.25,
    ),
    LaunchAnimationStep(
      name: 'click_game_card',
      durationMs: 320,
      holdMs: 40,
      curve: LaunchStepCurve.snapOut,
      partStates: {'flap': 1.0, 'power_led': 0.75},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      powerLedIntensity: 0.75,
      requiresClearance: true,
    ),
    LaunchAnimationStep(
      name: 'close_card_flap',
      durationMs: 220,
      curve: LaunchStepCurve.easeOut,
      partStates: {'flap': 0.0, 'power_led': 1.0},
      mediumVisible: false,
      mediumInsertion: 1.0,
      powerLedIntensity: 1.0,
    ),
  ];

  static const List<ConsoleMovingPart> _partsRearHandheld = [
    ConsoleMovingPart(
      id: 'opening',
      role: ConsolePartRole.opening,
      motion: ConsolePartMotion.glow,
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsRearHandheld = [
    LaunchAnimationStep(
      name: 'align_handheld_cart',
      durationMs: 180,
      curve: LaunchStepCurve.easeOut,
      partStates: {'opening': 1.0, 'power_led': 0.0},
      mediumVisible: true,
      mediumInsertion: 0.14,
      mediumOffset: Offset(0, -0.34),
    ),
    LaunchAnimationStep(
      name: 'slide_into_handheld',
      durationMs: 340,
      holdMs: 40,
      curve: LaunchStepCurve.snapOut,
      partStates: {'opening': 1.0, 'power_led': 0.55},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      powerLedIntensity: 0.55,
      requiresClearance: true,
    ),
    LaunchAnimationStep(
      name: 'handheld_power_led',
      durationMs: 200,
      curve: LaunchStepCurve.easeOut,
      partStates: {'opening': 0.4, 'power_led': 1.0},
      mediumVisible: true,
      mediumInsertion: 1.0,
      powerLedIntensity: 1.0,
    ),
  ];

  static const List<ConsoleMovingPart> _partsHuCardSlide = [
    ConsoleMovingPart(
      id: 'opening',
      role: ConsolePartRole.opening,
      motion: ConsolePartMotion.glow,
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsHuCardSlide = [
    LaunchAnimationStep(
      name: 'align_hucard',
      durationMs: 200,
      curve: LaunchStepCurve.easeOut,
      partStates: {'opening': 1.0, 'power_led': 0.0},
      mediumVisible: true,
      mediumInsertion: 0.12,
      mediumOffset: Offset(0, 0.34),
    ),
    LaunchAnimationStep(
      name: 'slide_hucard',
      durationMs: 360,
      holdMs: 40,
      curve: LaunchStepCurve.snapOut,
      partStates: {'opening': 1.0, 'power_led': 1.0},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      powerLedIntensity: 1.0,
      requiresClearance: true,
    ),
  ];

  static const List<ConsoleMovingPart> _partsFloppySlot = [
    ConsoleMovingPart(
      id: 'opening',
      role: ConsolePartRole.opening,
      motion: ConsolePartMotion.glow,
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsFloppySlot = [
    LaunchAnimationStep(
      name: 'align_floppy',
      durationMs: 210,
      curve: LaunchStepCurve.easeOut,
      partStates: {'opening': 1.0, 'power_led': 0.15},
      mediumVisible: true,
      mediumInsertion: 0.12,
      mediumOffset: Offset(0, 0.32),
      powerLedIntensity: 0.15,
    ),
    LaunchAnimationStep(
      name: 'insert_floppy_drive',
      durationMs: 380,
      holdMs: 50,
      curve: LaunchStepCurve.easeInOut,
      partStates: {'opening': 0.6, 'power_led': 1.0},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      powerLedIntensity: 1.0,
      requiresClearance: true,
    ),
  ];

  static const List<ConsoleMovingPart> _partsCassetteDeck = [
    ConsoleMovingPart(
      id: 'door',
      role: ConsolePartRole.door,
      motion: ConsolePartMotion.rotate,
      hingePivot: Offset(0.5, 0.72),
    ),
    ConsoleMovingPart(
      id: 'spindle',
      role: ConsolePartRole.spindle,
      motion: ConsolePartMotion.spin,
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsCassetteDeck = [
    LaunchAnimationStep(
      name: 'open_deck',
      durationMs: 240,
      curve: LaunchStepCurve.easeOut,
      partStates: {'door': 1.0, 'spindle': 0.0, 'power_led': 0.1},
      mediumVisible: true,
      mediumInsertion: 0.10,
      mediumOffset: Offset(0, -0.32),
      powerLedIntensity: 0.1,
    ),
    LaunchAnimationStep(
      name: 'drop_cassette',
      durationMs: 320,
      curve: LaunchStepCurve.snapOut,
      partStates: {'door': 1.0, 'spindle': 0.2, 'power_led': 0.4},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      powerLedIntensity: 0.4,
      requiresClearance: true,
    ),
    LaunchAnimationStep(
      name: 'close_deck_play',
      durationMs: 260,
      curve: LaunchStepCurve.easeInOut,
      partStates: {'door': 0.0, 'spindle': 1.0, 'power_led': 1.0},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumSpinTurns: 0.8,
      powerLedIntensity: 1.0,
    ),
  ];

  static const List<ConsoleMovingPart> _partsArcadeBoard = [
    ConsoleMovingPart(
      id: 'opening',
      role: ConsolePartRole.opening,
      motion: ConsolePartMotion.glow,
    ),
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsArcadeBoard = [
    LaunchAnimationStep(
      name: 'align_jamma_board',
      durationMs: 200,
      curve: LaunchStepCurve.easeOut,
      partStates: {'opening': 1.0, 'power_led': 0.15},
      mediumVisible: true,
      mediumInsertion: 0.15,
      mediumOffset: Offset(0, -0.30),
      powerLedIntensity: 0.15,
    ),
    LaunchAnimationStep(
      name: 'seat_jamma_power_on',
      durationMs: 380,
      holdMs: 50,
      curve: LaunchStepCurve.snapOut,
      partStates: {'opening': 1.0, 'power_led': 1.0},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      powerLedIntensity: 1.0,
      requiresClearance: true,
    ),
  ];

  static const List<ConsoleMovingPart> _partsDigitalOnly = [
    ConsoleMovingPart(
      id: 'power_led',
      role: ConsolePartRole.powerLed,
      motion: ConsolePartMotion.glow,
    ),
  ];

  static const List<LaunchAnimationStep> _stepsDigitalOnly = [
    LaunchAnimationStep(
      name: 'digital_materialize',
      durationMs: 240,
      curve: LaunchStepCurve.easeOut,
      partStates: {'power_led': 0.4},
      mediumVisible: true,
      mediumInsertion: 0.25,
      mediumOffset: Offset(0, -0.08),
      powerLedIntensity: 0.4,
    ),
    LaunchAnimationStep(
      name: 'digital_verify_lock',
      durationMs: 340,
      holdMs: 60,
      curve: LaunchStepCurve.snapOut,
      partStates: {'power_led': 1.0},
      mediumVisible: true,
      mediumInsertion: 1.0,
      mediumOffset: Offset.zero,
      powerLedIntensity: 1.0,
    ),
  ];

  // ---------------------------------------------------------------------------
  // Complete console catalog: 19 Cartouche consoles + all RewindBox consoles
  // absent from Cartouche.
  // ---------------------------------------------------------------------------

  static final List<ConsoleLaunchProfile> allProfiles =
      List<ConsoleLaunchProfile>.unmodifiable([
    // ==================== CARTOUCHE 19 CONSOLES ====================
    const ConsoleLaunchProfile(
      id: 'nes',
      aliases: ['nes-hacks'],
      displayName: 'Nintendo Entertainment System',
      manufacturer: 'Nintendo',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeNesCart,
      loadMechanism: ConsoleLoadMechanism.frontLoaderDrop,
      mechanismSummaryFr:
          'Ouverture de la trappe frontale, glissement horizontal et abaissement de la cartouche',
      mechanismSummaryEn:
          'Front bay door opens, cartridge slides in horizontally and presses down',
      consoleBodyColor: Color(0xFFD7D9DE),
      consoleTrimColor: Color(0xFF474B54),
      consoleAccentColor: Color(0xFFC53030),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.56),
      movingParts: _partsNesFrontLoader,
      launchSteps: _stepsNesFrontLoader,
    ),
    const ConsoleLaunchProfile(
      id: 'snes',
      aliases: ['sfc', 'snes-hacks', 'sfc-hacks', 'superfamicom'],
      displayName: 'Super Nintendo',
      manufacturer: 'Nintendo',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeSnesCartPal,
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Insertion verticale de la cartouche dans la fente supérieure à volets',
      mechanismSummaryEn:
          'Vertical cartridge insertion into spring-flapped top slot',
      consoleBodyColor: Color(0xFFC9CDD4),
      consoleTrimColor: Color(0xFF7B808C),
      consoleAccentColor: Color(0xFF5A67D8),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    const ConsoleLaunchProfile(
      id: 'n64',
      aliases: ['nintendo64'],
      displayName: 'Nintendo 64',
      manufacturer: 'Nintendo',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeN64Cart,
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Ouverture des deux volets anti-poussière et insertion verticale du Game Pak N64 (modèle original RewindBox)',
      mechanismSummaryEn:
          'Twin dust flaps part open for vertical N64 Game Pak insertion (original RewindBox model)',
      consoleBodyColor: Color(0xFF282B33),
      consoleTrimColor: Color(0xFF3F4450),
      consoleAccentColor: Color(0xFF2B6CB0),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    const ConsoleLaunchProfile(
      id: 'gc',
      aliases: ['gamecube', 'ngc'],
      displayName: 'Nintendo GameCube',
      manufacturer: 'Nintendo',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.miniDvd,
      supportedMedia: {PhysicalMediumKind.miniDvd},
      mediumShape: shapeGameCubeMiniDvd,
      loadMechanism: ConsoleLoadMechanism.topDiscLid,
      mechanismSummaryFr:
          'Ouverture du capot supérieur articulé, pose du mini-DVD 80 mm sur le moyeu et fermeture',
      mechanismSummaryEn:
          'Top hinged lid opens, 80 mm mini-DVD seats on spindle and lid closes',
      consoleBodyColor: Color(0xFF4F46A5),
      consoleTrimColor: Color(0xFF39327D),
      consoleAccentColor: Color(0xFF818CF8),
      powerLedColor: Color(0xFFF97316),
      consoleAspectRatio: 1.15,
      insertionPoint: Offset(0.5, 0.48),
      movingParts: _partsTopDiscLid,
      launchSteps: _stepsTopDiscLid,
    ),
    const ConsoleLaunchProfile(
      id: 'wii',
      displayName: 'Nintendo Wii',
      manufacturer: 'Nintendo',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.dvd,
      supportedMedia: {PhysicalMediumKind.dvd, PhysicalMediumKind.digital},
      mediumShape: shapeWiiOptical,
      loadMechanism: ConsoleLoadMechanism.slotInDrive,
      mechanismSummaryFr:
          'Aspiration du disque optique par la fente mange-disque illuminée en bleu',
      mechanismSummaryEn:
          'Slot-in optical drive pulls disc smoothly behind blue-lit bezel',
      consoleBodyColor: Color(0xFFF1F5F9),
      consoleTrimColor: Color(0xFFCBD5E1),
      consoleAccentColor: Color(0xFF38BDF8),
      powerLedColor: Color(0xFF22C55E),
      insertionPoint: Offset(0.5, 0.44),
      movingParts: _partsSlotInDrive,
      launchSteps: _stepsSlotInDrive,
    ),
    const ConsoleLaunchProfile(
      id: 'switch',
      aliases: ['nx'],
      displayName: 'Nintendo Switch',
      manufacturer: 'Nintendo',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.gameCard,
      supportedMedia: {
        PhysicalMediumKind.gameCard,
        PhysicalMediumKind.digital,
      },
      mediumShape: shapeSwitchCard,
      loadMechanism: ConsoleLoadMechanism.topCardSlot,
      mechanismSummaryFr:
          'Ouverture du cache supérieur, clic de la carte de jeu Switch et fermeture du capot',
      mechanismSummaryEn:
          'Top slot cap lifts, Switch Game Card clicks in and cap closes',
      consoleBodyColor: Color(0xFF252830),
      consoleTrimColor: Color(0xFF3C414D),
      consoleAccentColor: Color(0xFFE60012),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.75,
      insertionPoint: Offset(0.68, 0.24),
      movingParts: _partsCardSlot,
      launchSteps: _stepsCardSlot,
    ),
    const ConsoleLaunchProfile(
      id: 'gb',
      aliases: ['gb-hacks', 'gbh', 'gameboy'],
      displayName: 'Game Boy',
      manufacturer: 'Nintendo',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeGbCart,
      loadMechanism: ConsoleLoadMechanism.rearHandheldSlot,
      mechanismSummaryFr:
          'Glissement de la cartouche à coin biseauté dans la fente arrière',
      mechanismSummaryEn:
          'Notched-corner cartridge slides downward into rear handheld slot',
      consoleBodyColor: Color(0xFFD5D4CE),
      consoleTrimColor: Color(0xFF7B808A),
      consoleAccentColor: Color(0xFF8B1D41),
      powerLedColor: Color(0xFFEF4444),
      consoleAspectRatio: 0.72,
      insertionPoint: Offset(0.5, 0.26),
      movingParts: _partsRearHandheld,
      launchSteps: _stepsRearHandheld,
    ),
    const ConsoleLaunchProfile(
      id: 'gbc',
      aliases: ['gbc-hacks', 'gameboycolor'],
      displayName: 'Game Boy Color',
      manufacturer: 'Nintendo',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeGbcCart,
      loadMechanism: ConsoleLoadMechanism.rearHandheldSlot,
      mechanismSummaryFr:
          'Glissement de la cartouche Game Boy Color dans la fente arrière',
      mechanismSummaryEn:
          'Game Boy Color cartridge slides into rear handheld bay',
      consoleBodyColor: Color(0xFF5B48B8),
      consoleTrimColor: Color(0xFF3B3078),
      consoleAccentColor: Color(0xFF38BDF8),
      powerLedColor: Color(0xFFEF4444),
      consoleAspectRatio: 0.72,
      insertionPoint: Offset(0.5, 0.26),
      movingParts: _partsRearHandheld,
      launchSteps: _stepsRearHandheld,
    ),
    const ConsoleLaunchProfile(
      id: 'gba',
      aliases: ['gba-hacks', 'gameboyadvance'],
      displayName: 'Game Boy Advance',
      manufacturer: 'Nintendo',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeGbaCart,
      loadMechanism: ConsoleLoadMechanism.rearHandheldSlot,
      mechanismSummaryFr:
          'Insertion de la cartouche compacte GBA dans la fente supérieure arrière',
      mechanismSummaryEn:
          'Compact GBA cartridge slides flush into top rear slot',
      consoleBodyColor: Color(0xFF4F46A5),
      consoleTrimColor: Color(0xFF8B92A1),
      consoleAccentColor: Color(0xFF818CF8),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.55,
      insertionPoint: Offset(0.5, 0.24),
      movingParts: _partsRearHandheld,
      launchSteps: _stepsRearHandheld,
    ),
    const ConsoleLaunchProfile(
      id: 'ds',
      aliases: ['nds', 'nintendods'],
      displayName: 'Nintendo DS',
      manufacturer: 'Nintendo',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.gameCard,
      supportedMedia: {
        PhysicalMediumKind.gameCard,
        PhysicalMediumKind.digital,
      },
      mediumShape: shapeDsCard,
      loadMechanism: ConsoleLoadMechanism.topCardSlot,
      mechanismSummaryFr:
          'Insertion à ressort de la carte Nintendo DS dans le Slot-1',
      mechanismSummaryEn: 'Spring-loaded Nintendo DS Game Card clicks into Slot-1',
      consoleBodyColor: Color(0xFF2B2F38),
      consoleTrimColor: Color(0xFF525866),
      consoleAccentColor: Color(0xFF94A3B8),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.35,
      insertionPoint: Offset(0.5, 0.24),
      movingParts: _partsCardSlot,
      launchSteps: _stepsCardSlot,
    ),
    const ConsoleLaunchProfile(
      id: 'ps1',
      aliases: ['psx', 'playstation'],
      displayName: 'PlayStation',
      manufacturer: 'Sony',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.cd,
      supportedMedia: {PhysicalMediumKind.cd},
      mediumShape: shapePs1Cd,
      loadMechanism: ConsoleLoadMechanism.topDiscLid,
      mechanismSummaryFr:
          'Ouverture du capot circulaire gris, pose du CD noir PlayStation et fermeture',
      mechanismSummaryEn:
          'Circular grey disc lid opens, black PlayStation CD seats and lid latches',
      consoleBodyColor: Color(0xFFC5C9D0),
      consoleTrimColor: Color(0xFF7B818C),
      consoleAccentColor: Color(0xFF3B82F6),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.35,
      insertionPoint: Offset(0.5, 0.48),
      movingParts: _partsTopDiscLid,
      launchSteps: _stepsTopDiscLid,
    ),
    const ConsoleLaunchProfile(
      id: 'ps2',
      aliases: ['playstation2'],
      displayName: 'PlayStation 2',
      manufacturer: 'Sony',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.dvd,
      supportedMedia: {PhysicalMediumKind.dvd, PhysicalMediumKind.cd},
      mediumShape: shapePs2Dvd,
      loadMechanism: ConsoleLoadMechanism.motorizedTray,
      mechanismSummaryFr:
          'Sortie du tiroir motorisé, pose du DVD argenté ou du CD bleu PS2 et rétraction',
      mechanismSummaryEn:
          'Motorized front tray extends, PS2 silver DVD or blue CD seats and tray retracts',
      consoleBodyColor: Color(0xFF1A1D24),
      consoleTrimColor: Color(0xFF303542),
      consoleAccentColor: Color(0xFF2563EB),
      powerLedColor: Color(0xFF38BDF8),
      consoleAspectRatio: 1.55,
      insertionPoint: Offset(0.5, 0.54),
      movingParts: _partsMotorizedTray,
      launchSteps: _stepsMotorizedTray,
    ),
    const ConsoleLaunchProfile(
      id: 'psp',
      aliases: ['playstationportable'],
      displayName: 'PlayStation Portable',
      manufacturer: 'Sony',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.umd,
      supportedMedia: {PhysicalMediumKind.umd, PhysicalMediumKind.digital},
      mediumShape: shapePspUmd,
      loadMechanism: ConsoleLoadMechanism.umdRearDoor,
      mechanismSummaryFr:
          'Ouverture du capot UMD arrière, glissement du boîtier UMD 60 mm et verrouillage',
      mechanismSummaryEn:
          'Rear hinged UMD door swings open, 60 mm UMD slides into cradle and door latches',
      consoleBodyColor: Color(0xFF1D2026),
      consoleTrimColor: Color(0xFF9CA3AF),
      consoleAccentColor: Color(0xFFCBD5E1),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.85,
      insertionPoint: Offset(0.5, 0.48),
      movingParts: _partsUmdRearDoor,
      launchSteps: _stepsUmdRearDoor,
    ),
    const ConsoleLaunchProfile(
      id: 'vita',
      aliases: ['psvita'],
      displayName: 'PlayStation Vita',
      manufacturer: 'Sony',
      inCartouche: true,
      cartoucheAnimated: false, // Listed as "coming soon" in Cartouche
      defaultMedium: PhysicalMediumKind.gameCard,
      supportedMedia: {
        PhysicalMediumKind.gameCard,
        PhysicalMediumKind.digital,
      },
      mediumShape: shapeVitaCard,
      loadMechanism: ConsoleLoadMechanism.topCardSlot,
      mechanismSummaryFr:
          'Ouverture du clapet supérieur et clic de la carte PS Vita',
      mechanismSummaryEn: 'Top slot flap opens and PS Vita Game Card clicks in',
      consoleBodyColor: Color(0xFF1A1E26),
      consoleTrimColor: Color(0xFF3F4654),
      consoleAccentColor: Color(0xFF2B7FFF),
      powerLedColor: Color(0xFF3B82F6),
      consoleAspectRatio: 1.85,
      insertionPoint: Offset(0.62, 0.24),
      movingParts: _partsCardSlot,
      launchSteps: _stepsCardSlot,
    ),
    const ConsoleLaunchProfile(
      id: 'sms',
      aliases: ['mastersystem'],
      displayName: 'Sega Master System',
      manufacturer: 'Sega',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeMasterSystemCart,
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Insertion verticale de la cartouche Master System dans la fente supérieure',
      mechanismSummaryEn:
          'Master System cartridge lowers straight into top slot',
      consoleBodyColor: Color(0xFF1D2026),
      consoleTrimColor: Color(0xFF3B3F4A),
      consoleAccentColor: Color(0xFFE53E3E),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    const ConsoleLaunchProfile(
      id: 'md',
      aliases: ['genesis', 'megadrive', 'md-hacks', 'genesis-hacks'],
      displayName: 'Sega Mega Drive / Genesis',
      manufacturer: 'Sega',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeMegaDriveCart,
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Ouverture des volets supérieurs et insertion verticale de la cartouche Mega Drive',
      mechanismSummaryEn:
          'Top dust flaps part for vertical Mega Drive / Genesis cartridge seating',
      consoleBodyColor: Color(0xFF1A1D22),
      consoleTrimColor: Color(0xFF383C46),
      consoleAccentColor: Color(0xFF2563EB),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    const ConsoleLaunchProfile(
      id: 'dc',
      aliases: ['dreamcast'],
      displayName: 'Sega Dreamcast',
      manufacturer: 'Sega',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.gdRom,
      supportedMedia: {PhysicalMediumKind.gdRom, PhysicalMediumKind.cd},
      mediumShape: shapeDreamcastGdRom,
      loadMechanism: ConsoleLoadMechanism.topDiscLid,
      mechanismSummaryFr:
          'Ouverture du capot supérieur blanc, pose du GD-ROM double anneau et fermeture',
      mechanismSummaryEn:
          'White top disc lid opens, dual-ring GD-ROM seats on spindle and lid closes',
      consoleBodyColor: Color(0xFFECEEF2),
      consoleTrimColor: Color(0xFFCBD5E1),
      consoleAccentColor: Color(0xFFF97316),
      powerLedColor: Color(0xFFF97316),
      consoleAspectRatio: 1.25,
      insertionPoint: Offset(0.5, 0.48),
      movingParts: _partsTopDiscLid,
      launchSteps: _stepsTopDiscLid,
    ),
    const ConsoleLaunchProfile(
      id: 'xbox',
      displayName: 'Microsoft Xbox',
      manufacturer: 'Microsoft',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.dvd,
      supportedMedia: {PhysicalMediumKind.dvd},
      mediumShape: shapeXboxDvd,
      loadMechanism: ConsoleLoadMechanism.motorizedTray,
      mechanismSummaryFr:
          'Sortie du tiroir motorisé frontal, pose du DVD Xbox et fermeture',
      mechanismSummaryEn: 'Motorized front tray opens, Xbox DVD seats and retracts',
      consoleBodyColor: Color(0xFF191D1A),
      consoleTrimColor: Color(0xFF2D3830),
      consoleAccentColor: Color(0xFF22C55E),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.5,
      insertionPoint: Offset(0.5, 0.54),
      movingParts: _partsMotorizedTray,
      launchSteps: _stepsMotorizedTray,
    ),
    const ConsoleLaunchProfile(
      id: 'xbox360',
      aliases: ['xenia'],
      displayName: 'Microsoft Xbox 360',
      manufacturer: 'Microsoft',
      inCartouche: true,
      cartoucheAnimated: true,
      defaultMedium: PhysicalMediumKind.dvd,
      supportedMedia: {PhysicalMediumKind.dvd, PhysicalMediumKind.digital},
      mediumShape: shapeXboxDvd,
      loadMechanism: ConsoleLoadMechanism.motorizedTray,
      mechanismSummaryFr:
          'Sortie du tiroir motorisé Xbox 360, pose du DVD et fermeture (ou activation XBLA)',
      mechanismSummaryEn:
          'Xbox 360 motorized tray slides out, DVD seats and retracts (or XBLA digital boot)',
      consoleBodyColor: Color(0xFFE9ECEF),
      consoleTrimColor: Color(0xFF94A3B8),
      consoleAccentColor: Color(0xFF16A34A),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.55,
      insertionPoint: Offset(0.5, 0.54),
      movingParts: _partsMotorizedTray,
      launchSteps: _stepsMotorizedTray,
    ),

    // ============ REWINDBOX CONSOLES ABSENT FROM CARTOUCHE ============

    // --- Nintendo (absent from Cartouche) ---
    const ConsoleLaunchProfile(
      id: 'switch2',
      aliases: ['s2arm', 'nintendoswitch2'],
      displayName: 'Nintendo Switch 2',
      manufacturer: 'Nintendo',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.gameCard,
      supportedMedia: {
        PhysicalMediumKind.gameCard,
        PhysicalMediumKind.digital,
      },
      mediumShape: shapeSwitch2Card,
      loadMechanism: ConsoleLoadMechanism.topCardSlot,
      mechanismSummaryFr:
          'Ouverture du cache supérieur, insertion de la carte Switch 2 rouge carmin et fermeture',
      mechanismSummaryEn:
          'Top slot cap lifts, crimson Switch 2 Game Card clicks in and cap latches',
      consoleBodyColor: Color(0xFF1C1F26),
      consoleTrimColor: Color(0xFF343A46),
      consoleAccentColor: Color(0xFFE11D48),
      powerLedColor: Color(0xFFFB7185),
      consoleAspectRatio: 1.82,
      insertionPoint: Offset(0.68, 0.24),
      movingParts: _partsCardSlot,
      launchSteps: _stepsCardSlot,
    ),
    const ConsoleLaunchProfile(
      id: '3ds',
      aliases: ['n3ds', 'threeds', 'nintendo3ds'],
      displayName: 'Nintendo 3DS',
      manufacturer: 'Nintendo',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.gameCard,
      supportedMedia: {
        PhysicalMediumKind.gameCard,
        PhysicalMediumKind.digital,
      },
      mediumShape: shape3dsCard,
      loadMechanism: ConsoleLoadMechanism.topCardSlot,
      mechanismSummaryFr:
          'Insertion à ressort de la carte blanche 3DS à ergot latéral dans la fente arrière',
      mechanismSummaryEn:
          'White tabbed 3DS Game Card clicks into spring-loaded rear slot',
      consoleBodyColor: Color(0xFF1D3557),
      consoleTrimColor: Color(0xFF457B9D),
      consoleAccentColor: Color(0xFFE63946),
      powerLedColor: Color(0xFF38BDF8),
      consoleAspectRatio: 1.4,
      insertionPoint: Offset(0.5, 0.24),
      movingParts: _partsCardSlot,
      launchSteps: _stepsCardSlot,
    ),
    const ConsoleLaunchProfile(
      id: 'wiiu',
      displayName: 'Nintendo Wii U',
      manufacturer: 'Nintendo',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.dvd,
      supportedMedia: {PhysicalMediumKind.dvd, PhysicalMediumKind.digital},
      mediumShape: shapeWiiUOptical,
      loadMechanism: ConsoleLoadMechanism.slotInDrive,
      mechanismSummaryFr:
          'Aspiration du disque optique Wii U à bords arrondis par la fente frontale',
      mechanismSummaryEn:
          'Front slot-in optical drive draws rounded-edge Wii U disc inside',
      consoleBodyColor: Color(0xFF1B1F27),
      consoleTrimColor: Color(0xFF3B4252),
      consoleAccentColor: Color(0xFF0EA5E9),
      powerLedColor: Color(0xFF38BDF8),
      consoleAspectRatio: 1.6,
      insertionPoint: Offset(0.5, 0.44),
      movingParts: _partsSlotInDrive,
      launchSteps: _stepsSlotInDrive,
    ),
    const ConsoleLaunchProfile(
      id: 'fc',
      aliases: ['famicom'],
      displayName: 'Nintendo Famicom',
      manufacturer: 'Nintendo',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeFamicomCart,
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Insertion verticale de la cartouche Famicom compacte au-dessus du levier d’éjection',
      mechanismSummaryEn:
          'Compact Famicom cartridge seats vertically above central eject lever',
      consoleBodyColor: Color(0xFFF3EFE6),
      consoleTrimColor: Color(0xFF8B1D2C),
      consoleAccentColor: Color(0xFFD64541),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    const ConsoleLaunchProfile(
      id: 'fds',
      displayName: 'Famicom Disk System',
      manufacturer: 'Nintendo',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.floppyDisk,
      supportedMedia: {PhysicalMediumKind.floppyDisk},
      mediumShape: shapeFdsQuickDisk,
      loadMechanism: ConsoleLoadMechanism.floppyDriveSlot,
      mechanismSummaryFr:
          'Insertion du Quick Disk jaune double face dans la fente du lecteur FDS',
      mechanismSummaryEn:
          'Yellow Quick Disk slides smoothly into Famicom Disk System front slot',
      consoleBodyColor: Color(0xFF9B1C2E),
      consoleTrimColor: Color(0xFFE5DEC9),
      consoleAccentColor: Color(0xFFE6C235),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.56),
      movingParts: _partsFloppySlot,
      launchSteps: _stepsFloppySlot,
    ),
    ConsoleLaunchProfile(
      id: 'vb',
      aliases: ['virtualboy'],
      displayName: 'Virtual Boy',
      manufacturer: 'Nintendo',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeHandheldGenericCart.copyWith(
        shapeId: 'vb_cart',
        bodyColor: const Color(0xFF22242A),
        accentColor: const Color(0xFFEF4444),
      ),
      loadMechanism: ConsoleLoadMechanism.rearHandheldSlot,
      mechanismSummaryFr:
          'Insertion de la cartouche Virtual Boy dans la fente inférieure de la visière',
      mechanismSummaryEn: 'Virtual Boy cartridge seats into lower visor slot',
      consoleBodyColor: Color(0xFFB91C1C),
      consoleTrimColor: Color(0xFF1F2229),
      consoleAccentColor: Color(0xFFEF4444),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.28),
      movingParts: _partsRearHandheld,
      launchSteps: _stepsRearHandheld,
    ),
    ConsoleLaunchProfile(
      id: 'mini',
      aliases: ['pokemini'],
      displayName: 'Pokémon Mini',
      manufacturer: 'Nintendo',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeHandheldGenericCart.copyWith(
        shapeId: 'pokemini_cart',
        bodyColor: const Color(0xFFCBD5E1),
        accentColor: const Color(0xFF3B82F6),
      ),
      loadMechanism: ConsoleLoadMechanism.rearHandheldSlot,
      mechanismSummaryFr:
          'Glissement de la mini-cartouche Pokémon Mini au dos de la console',
      mechanismSummaryEn: 'Tiny Pokémon Mini cartridge slides into rear bay',
      consoleBodyColor: Color(0xFF2563EB),
      consoleTrimColor: Color(0xFFF8FAFC),
      consoleAccentColor: Color(0xFFFACC15),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 0.78,
      insertionPoint: Offset(0.5, 0.28),
      movingParts: _partsRearHandheld,
      launchSteps: _stepsRearHandheld,
    ),
    ConsoleLaunchProfile(
      id: 'gw',
      aliases: ['gameandwatch'],
      displayName: 'Game & Watch',
      manufacturer: 'Nintendo',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.digital,
      supportedMedia: {PhysicalMediumKind.digital},
      mediumShape: shapeDigitalBadge.copyWith(
        shapeId: 'gw_builtin',
        bodyColor: const Color(0xFF7C2D12),
        accentColor: const Color(0xFFEAB308),
      ),
      loadMechanism: ConsoleLoadMechanism.digitalActivation,
      mechanismSummaryFr:
          'Mise sous tension directe du jeu LCD intégré (sans support amovible)',
      mechanismSummaryEn:
          'Direct power-on of built-in LCD hardware game (no removable medium)',
      consoleBodyColor: Color(0xFF8B1E24),
      consoleTrimColor: Color(0xFFD6B56A),
      consoleAccentColor: Color(0xFFEAB308),
      powerLedColor: Color(0xFFFACC15),
      consoleAspectRatio: 1.65,
      movingParts: _partsDigitalOnly,
      launchSteps: _stepsDigitalOnly,
    ),
    ConsoleLaunchProfile(
      id: 'satellaview',
      displayName: 'Satellaview (BS-X)',
      manufacturer: 'Nintendo',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.digital,
      supportedMedia: {PhysicalMediumKind.digital},
      mediumShape: shapeDigitalBadge.copyWith(
        shapeId: 'bsx_broadcast',
        bodyColor: const Color(0xFF312E81),
        accentColor: const Color(0xFF38BDF8),
      ),
      loadMechanism: ConsoleLoadMechanism.digitalActivation,
      mechanismSummaryFr:
          'Activation de la diffusion satellite BS-X / mémoire flash Satellaview',
      mechanismSummaryEn: 'BS-X satellite memory pack activation',
      consoleBodyColor: Color(0xFF334155),
      consoleTrimColor: Color(0xFF64748B),
      consoleAccentColor: Color(0xFF38BDF8),
      powerLedColor: Color(0xFF38BDF8),
      movingParts: _partsDigitalOnly,
      launchSteps: _stepsDigitalOnly,
    ),

    // --- Sony (absent from Cartouche) ---
    const ConsoleLaunchProfile(
      id: 'ps3',
      aliases: ['rpcs3', 'playstation3'],
      displayName: 'PlayStation 3',
      manufacturer: 'Sony',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.bluRay,
      supportedMedia: {
        PhysicalMediumKind.bluRay,
        PhysicalMediumKind.digital,
      },
      mediumShape: shapePs3BluRay,
      loadMechanism: ConsoleLoadMechanism.slotInDrive,
      mechanismSummaryFr:
          'Aspiration du disque Blu-ray par la fente frontale PS3 (ou activation PSN)',
      mechanismSummaryEn:
          'Front slot-in drive pulls Blu-ray Disc inside PS3 (or PSN digital activation)',
      consoleBodyColor: Color(0xFF14171F),
      consoleTrimColor: Color(0xFF475569),
      consoleAccentColor: Color(0xFF3B82F6),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.55,
      insertionPoint: Offset(0.5, 0.44),
      movingParts: _partsSlotInDrive,
      launchSteps: _stepsSlotInDrive,
    ),
    ConsoleLaunchProfile(
      id: 'pspminis',
      displayName: 'PSP Minis',
      manufacturer: 'Sony',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.digital,
      supportedMedia: {PhysicalMediumKind.digital},
      mediumShape: shapeDigitalBadge.copyWith(
        shapeId: 'psp_minis_digital',
        bodyColor: const Color(0xFF1E2430),
        accentColor: const Color(0xFF60A5FA),
      ),
      loadMechanism: ConsoleLoadMechanism.digitalActivation,
      mechanismSummaryFr:
          'Lancement direct d’une édition numérique PlayStation Store Minis',
      mechanismSummaryEn: 'Direct PlayStation Store Minis digital launch',
      consoleBodyColor: Color(0xFF1D2026),
      consoleTrimColor: Color(0xFF64748B),
      consoleAccentColor: Color(0xFF60A5FA),
      powerLedColor: Color(0xFF22C55E),
      movingParts: _partsDigitalOnly,
      launchSteps: _stepsDigitalOnly,
    ),

    // --- Sega (absent from Cartouche) ---
    ConsoleLaunchProfile(
      id: 'sat',
      aliases: ['saturn', 'segasaturn'],
      displayName: 'Sega Saturn',
      manufacturer: 'Sega',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cd,
      supportedMedia: {PhysicalMediumKind.cd},
      mediumShape: shapeStandardCd.copyWith(
        shapeId: 'saturn_cd',
        accentColor: const Color(0xFF3B82F6),
      ),
      loadMechanism: ConsoleLoadMechanism.topDiscLid,
      mechanismSummaryFr:
          'Ouverture du capot circulaire supérieur Sega Saturn, pose du CD-ROM et fermeture',
      mechanismSummaryEn:
          'Sega Saturn top circular lid opens, CD-ROM seats on spindle and lid closes',
      consoleBodyColor: Color(0xFF1E222A),
      consoleTrimColor: Color(0xFF3B4252),
      consoleAccentColor: Color(0xFF3B82F6),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.35,
      insertionPoint: Offset(0.5, 0.48),
      movingParts: _partsTopDiscLid,
      launchSteps: _stepsTopDiscLid,
    ),
    const ConsoleLaunchProfile(
      id: 'gg',
      aliases: ['gg-hacks', 'gamegear'],
      displayName: 'Sega Game Gear',
      manufacturer: 'Sega',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeGameGearCart,
      loadMechanism: ConsoleLoadMechanism.rearHandheldSlot,
      mechanismSummaryFr:
          'Insertion verticale de la cartouche bombée Game Gear dans la fente arrière',
      mechanismSummaryEn:
          'Curved Game Gear cartridge slides downward into rear portable slot',
      consoleBodyColor: Color(0xFF242830),
      consoleTrimColor: Color(0xFF475569),
      consoleAccentColor: Color(0xFF38A169),
      powerLedColor: Color(0xFFEF4444),
      consoleAspectRatio: 1.65,
      insertionPoint: Offset(0.5, 0.24),
      movingParts: _partsRearHandheld,
      launchSteps: _stepsRearHandheld,
    ),
    ConsoleLaunchProfile(
      id: 'mcd',
      aliases: ['scd', 'segacd', 'megacd'],
      displayName: 'Sega Mega-CD / Sega CD',
      manufacturer: 'Sega',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cd,
      supportedMedia: {PhysicalMediumKind.cd},
      mediumShape: shapeStandardCd.copyWith(
        shapeId: 'megacd_cd',
        accentColor: const Color(0xFF2563EB),
      ),
      loadMechanism: ConsoleLoadMechanism.topDiscLid,
      mechanismSummaryFr:
          'Ouverture du capot CD Mega-CD, pose du disque sur le moyeu et fermeture',
      mechanismSummaryEn:
          'Mega-CD / Sega CD lid opens, CD seats on spindle and lid closes',
      consoleBodyColor: Color(0xFF1A1D24),
      consoleTrimColor: Color(0xFF333947),
      consoleAccentColor: Color(0xFFEF4444),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.45,
      insertionPoint: Offset(0.5, 0.48),
      movingParts: _partsTopDiscLid,
      launchSteps: _stepsTopDiscLid,
    ),
    const ConsoleLaunchProfile(
      id: '32x',
      aliases: ['sega32x'],
      displayName: 'Sega 32X',
      manufacturer: 'Sega',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shape32xCart,
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Insertion verticale de la cartouche 32X dans le module supérieur Mega Drive',
      mechanismSummaryEn:
          'Vertical 32X cartridge insertion into top 32X expansion slot',
      consoleBodyColor: Color(0xFF1A1D24),
      consoleTrimColor: Color(0xFF3B404E),
      consoleAccentColor: Color(0xFFF59E0B),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    ConsoleLaunchProfile(
      id: 'sg1k',
      aliases: ['sg1000', 'mark3'],
      displayName: 'Sega SG-1000 / Mark III',
      manufacturer: 'Sega',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeMasterSystemCart.copyWith(
        shapeId: 'sg1000_cart',
        bodyColor: const Color(0xFFE2E8F0),
        accentColor: const Color(0xFF2563EB),
      ),
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Insertion verticale de la cartouche SG-1000 / Mark III',
      mechanismSummaryEn: 'Vertical SG-1000 / Mark III cartridge insertion',
      consoleBodyColor: Color(0xFFE5E7EB),
      consoleTrimColor: Color(0xFF374151),
      consoleAccentColor: Color(0xFF2563EB),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    ConsoleLaunchProfile(
      id: 'pico',
      aliases: ['segapico'],
      displayName: 'Sega Pico',
      manufacturer: 'Sega',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeMegaDriveCart.copyWith(
        shapeId: 'pico_storyware',
        bodyColor: const Color(0xFF2563EB),
        accentColor: const Color(0xFFFACC15),
      ),
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Insertion de la cartouche-livre Storyware dans la fente Sega Pico',
      mechanismSummaryEn: 'Storyware book cartridge seats into Sega Pico slot',
      consoleBodyColor: Color(0xFF2563EB),
      consoleTrimColor: Color(0xFFEF4444),
      consoleAccentColor: Color(0xFFFACC15),
      powerLedColor: Color(0xFF22C55E),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    const ConsoleLaunchProfile(
      id: 'naomigd',
      displayName: 'Sega Naomi GD-ROM',
      manufacturer: 'Sega',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.gdRom,
      supportedMedia: {PhysicalMediumKind.gdRom},
      mediumShape: shapeDreamcastGdRom,
      loadMechanism: ConsoleLoadMechanism.topDiscLid,
      mechanismSummaryFr:
          'Pose du disque arcade GD-ROM dans le lecteur Naomi et fermeture du capot',
      mechanismSummaryEn: 'Naomi arcade GD-ROM seats on spindle and lid closes',
      consoleBodyColor: Color(0xFFE2E8F0),
      consoleTrimColor: Color(0xFF475569),
      consoleAccentColor: Color(0xFFF97316),
      powerLedColor: Color(0xFF22C55E),
      insertionPoint: Offset(0.5, 0.48),
      movingParts: _partsTopDiscLid,
      launchSteps: _stepsTopDiscLid,
    ),
    ConsoleLaunchProfile(
      id: 'triforce',
      displayName: 'Triforce',
      manufacturer: 'Sega / Nintendo / Namco',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.gdRom,
      supportedMedia: {PhysicalMediumKind.gdRom, PhysicalMediumKind.miniDvd},
      mediumShape: shapeDreamcastGdRom.copyWith(
        shapeId: 'triforce_gdrom',
        accentColor: const Color(0xFF6366F1),
      ),
      loadMechanism: ConsoleLoadMechanism.topDiscLid,
      mechanismSummaryFr:
          'Chargement du média GD-ROM arcade dans la borne Triforce',
      mechanismSummaryEn: 'Triforce arcade GD-ROM loads into top optical bay',
      consoleBodyColor: Color(0xFF312E81),
      consoleTrimColor: Color(0xFF4F46E5),
      consoleAccentColor: Color(0xFFFACC15),
      powerLedColor: Color(0xFF22C55E),
      insertionPoint: Offset(0.5, 0.48),
      movingParts: _partsTopDiscLid,
      launchSteps: _stepsTopDiscLid,
    ),

    // --- NEC / Hudson (absent from Cartouche) ---
    const ConsoleLaunchProfile(
      id: 'pce',
      aliases: ['tg16', 'pcengine', 'turbografx16'],
      displayName: 'PC Engine / TurboGrafx-16',
      manufacturer: 'NEC / Hudson',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.huCard,
      supportedMedia: {PhysicalMediumKind.huCard},
      mediumShape: shapeHuCard,
      loadMechanism: ConsoleLoadMechanism.frontHuCardSlide,
      mechanismSummaryFr:
          'Glissement frontal de la carte fine HuCard / TurboChip jusqu’au verrou',
      mechanismSummaryEn:
          'Credit-card-thin HuCard / TurboChip slides horizontally into front slot',
      consoleBodyColor: Color(0xFFF1F5F9),
      consoleTrimColor: Color(0xFF475569),
      consoleAccentColor: Color(0xFFE53E3E),
      powerLedColor: Color(0xFFEF4444),
      consoleAspectRatio: 1.35,
      insertionPoint: Offset(0.5, 0.62),
      movingParts: _partsHuCardSlide,
      launchSteps: _stepsHuCardSlide,
    ),
    ConsoleLaunchProfile(
      id: 'pccd',
      aliases: ['tgcd', 'pcenginecd', 'turbografxcd'],
      displayName: 'PC Engine CD / TurboGrafx-CD',
      manufacturer: 'NEC / Hudson',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cd,
      supportedMedia: {PhysicalMediumKind.cd},
      mediumShape: shapeStandardCd.copyWith(
        shapeId: 'pce_cd',
        accentColor: const Color(0xFFEF4444),
      ),
      loadMechanism: ConsoleLoadMechanism.topDiscLid,
      mechanismSummaryFr:
          'Ouverture du capot CD-ROM², pose du CD et fermeture',
      mechanismSummaryEn: 'CD-ROM² top lid opens, disc seats and lid closes',
      consoleBodyColor: Color(0xFFE2E8F0),
      consoleTrimColor: Color(0xFF475569),
      consoleAccentColor: Color(0xFFEF4444),
      powerLedColor: Color(0xFF22C55E),
      insertionPoint: Offset(0.5, 0.48),
      movingParts: _partsTopDiscLid,
      launchSteps: _stepsTopDiscLid,
    ),
    ConsoleLaunchProfile(
      id: 'pcfx',
      displayName: 'NEC PC-FX',
      manufacturer: 'NEC',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cd,
      supportedMedia: {PhysicalMediumKind.cd},
      mediumShape: shapeStandardCd.copyWith(
        shapeId: 'pcfx_cd',
        accentColor: const Color(0xFF6366F1),
      ),
      loadMechanism: ConsoleLoadMechanism.motorizedTray,
      mechanismSummaryFr:
          'Ouverture du lecteur CD tour PC-FX, pose du CD-ROM et fermeture',
      mechanismSummaryEn: 'PC-FX tower CD bay opens, CD-ROM seats and closes',
      consoleBodyColor: Color(0xFFE2E8F0),
      consoleTrimColor: Color(0xFF64748B),
      consoleAccentColor: Color(0xFF6366F1),
      powerLedColor: Color(0xFF22C55E),
      insertionPoint: Offset(0.5, 0.54),
      movingParts: _partsMotorizedTray,
      launchSteps: _stepsMotorizedTray,
    ),

    // --- SNK / Bandai / Atari / Classic Consoles (absent from Cartouche) ---
    const ConsoleLaunchProfile(
      id: 'neogeo',
      aliases: ['aes', 'mvs'],
      displayName: 'SNK Neo Geo',
      manufacturer: 'SNK',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeNeoGeoCart,
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Ouverture du double volet et insertion verticale de la méga-cartouche Neo Geo',
      mechanismSummaryEn:
          'Twin dust doors open for vertical Neo Geo AES/MVS mega-cartridge insertion',
      consoleBodyColor: Color(0xFF14161B),
      consoleTrimColor: Color(0xFF2D323E),
      consoleAccentColor: Color(0xFFD69E2E),
      powerLedColor: Color(0xFFF59E0B),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    ConsoleLaunchProfile(
      id: 'ngcd',
      aliases: ['neogeocd'],
      displayName: 'Neo Geo CD',
      manufacturer: 'SNK',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cd,
      supportedMedia: {PhysicalMediumKind.cd},
      mediumShape: shapeStandardCd.copyWith(
        shapeId: 'neogeocd_cd',
        accentColor: const Color(0xFFD69E2E),
      ),
      loadMechanism: ConsoleLoadMechanism.topDiscLid,
      mechanismSummaryFr:
          'Ouverture du capot supérieur Neo Geo CD, pose du CD et fermeture',
      mechanismSummaryEn: 'Neo Geo CD top lid opens, CD seats and lid latches',
      consoleBodyColor: Color(0xFF181A20),
      consoleTrimColor: Color(0xFF333845),
      consoleAccentColor: Color(0xFFD69E2E),
      powerLedColor: Color(0xFF22C55E),
      insertionPoint: Offset(0.5, 0.48),
      movingParts: _partsTopDiscLid,
      launchSteps: _stepsTopDiscLid,
    ),
    ConsoleLaunchProfile(
      id: 'ngp',
      aliases: ['ngpc', 'neogeopocket', 'neogeopocketcolor'],
      displayName: 'Neo Geo Pocket / Color',
      manufacturer: 'SNK',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeHandheldGenericCart.copyWith(
        shapeId: 'ngp_cart',
        bodyColor: const Color(0xFF334155),
        accentColor: const Color(0xFF38BDF8),
      ),
      loadMechanism: ConsoleLoadMechanism.rearHandheldSlot,
      mechanismSummaryFr:
          'Glissement de la cartouche Neo Geo Pocket dans la fente arrière',
      mechanismSummaryEn: 'Neo Geo Pocket cartridge slides into rear handheld bay',
      consoleBodyColor: Color(0xFF1E3A5F),
      consoleTrimColor: Color(0xFF64748B),
      consoleAccentColor: Color(0xFF38BDF8),
      powerLedColor: Color(0xFFEF4444),
      consoleAspectRatio: 1.55,
      insertionPoint: Offset(0.5, 0.25),
      movingParts: _partsRearHandheld,
      launchSteps: _stepsRearHandheld,
    ),
    ConsoleLaunchProfile(
      id: 'ws',
      aliases: ['wsc', 'wonderswan', 'wonderswancolor'],
      displayName: 'WonderSwan / Color',
      manufacturer: 'Bandai',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeHandheldGenericCart.copyWith(
        shapeId: 'ws_cart',
        bodyColor: const Color(0xFF3F4654),
        accentColor: const Color(0xFF38BDF8),
      ),
      loadMechanism: ConsoleLoadMechanism.rearHandheldSlot,
      mechanismSummaryFr:
          'Insertion de la cartouche WonderSwan dans la fente arrière inférieure',
      mechanismSummaryEn: 'WonderSwan cartridge seats into rear portable slot',
      consoleBodyColor: Color(0xFF1E293B),
      consoleTrimColor: Color(0xFF475569),
      consoleAccentColor: Color(0xFF38BDF8),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.6,
      insertionPoint: Offset(0.5, 0.25),
      movingParts: _partsRearHandheld,
      launchSteps: _stepsRearHandheld,
    ),
    const ConsoleLaunchProfile(
      id: '2600',
      aliases: ['5200', '7800', 'atari2600', 'atari5200', 'atari7800'],
      displayName: 'Atari 2600 / 5200 / 7800',
      manufacturer: 'Atari',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeAtariCart,
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Insertion verticale de la cartouche Atari dans la fente centrale',
      mechanismSummaryEn: 'Vertical Atari cartridge seats into central top slot',
      consoleBodyColor: Color(0xFF1F2024),
      consoleTrimColor: Color(0xFF7C4A26),
      consoleAccentColor: Color(0xFFDD6B20),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    ConsoleLaunchProfile(
      id: 'lynx',
      aliases: ['atarilynx'],
      displayName: 'Atari Lynx',
      manufacturer: 'Atari',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeHandheldGenericCart.copyWith(
        shapeId: 'lynx_cart',
        bodyColor: const Color(0xFF272A30),
        accentColor: const Color(0xFFF59E0B),
      ),
      loadMechanism: ConsoleLoadMechanism.rearHandheldSlot,
      mechanismSummaryFr:
          'Glissement de la fine cartouche Lynx dans la fente arrière',
      mechanismSummaryEn: 'Slim Atari Lynx card cartridge slides into rear bay',
      consoleBodyColor: Color(0xFF23262E),
      consoleTrimColor: Color(0xFF475569),
      consoleAccentColor: Color(0xFFF59E0B),
      powerLedColor: Color(0xFF22C55E),
      consoleAspectRatio: 1.8,
      insertionPoint: Offset(0.5, 0.25),
      movingParts: _partsRearHandheld,
      launchSteps: _stepsRearHandheld,
    ),
    ConsoleLaunchProfile(
      id: 'jag',
      aliases: ['atarijaguar'],
      displayName: 'Atari Jaguar',
      manufacturer: 'Atari',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeAtariCart.copyWith(
        shapeId: 'jaguar_cart',
        topArch: true,
        accentColor: const Color(0xFFDC2626),
      ),
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Insertion verticale de la cartouche Jaguar à poignée courbée',
      mechanismSummaryEn:
          'Curved-handle Jaguar cartridge inserts vertically into top slot',
      consoleBodyColor: Color(0xFF1F2229),
      consoleTrimColor: Color(0xFF3B404C),
      consoleAccentColor: Color(0xFFDC2626),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    ConsoleLaunchProfile(
      id: 'jagcd',
      aliases: ['atarijaguarcd'],
      displayName: 'Atari Jaguar CD',
      manufacturer: 'Atari',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cd,
      supportedMedia: {PhysicalMediumKind.cd},
      mediumShape: shapeStandardCd.copyWith(
        shapeId: 'jaguar_cd',
        accentColor: const Color(0xFFDC2626),
      ),
      loadMechanism: ConsoleLoadMechanism.topDiscLid,
      mechanismSummaryFr:
          'Ouverture du capot supérieur Jaguar CD, pose du disque et fermeture',
      mechanismSummaryEn: 'Jaguar CD top lid opens, CD seats and lid closes',
      consoleBodyColor: Color(0xFF1F2229),
      consoleTrimColor: Color(0xFF3B404C),
      consoleAccentColor: Color(0xFFDC2626),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.48),
      movingParts: _partsTopDiscLid,
      launchSteps: _stepsTopDiscLid,
    ),
    ConsoleLaunchProfile(
      id: '3do',
      displayName: 'Panasonic 3DO',
      manufacturer: '3DO / Panasonic',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cd,
      supportedMedia: {PhysicalMediumKind.cd},
      mediumShape: shapeStandardCd.copyWith(
        shapeId: '3do_cd',
        accentColor: const Color(0xFFF59E0B),
      ),
      loadMechanism: ConsoleLoadMechanism.motorizedTray,
      mechanismSummaryFr:
          'Ouverture du tiroir CD motorisé 3DO FZ-1, pose du disque et fermeture',
      mechanismSummaryEn: '3DO FZ-1 motorized tray opens, CD seats and retracts',
      consoleBodyColor: Color(0xFF1F2228),
      consoleTrimColor: Color(0xFF4B5563),
      consoleAccentColor: Color(0xFFF59E0B),
      powerLedColor: Color(0xFF22C55E),
      insertionPoint: Offset(0.5, 0.54),
      movingParts: _partsMotorizedTray,
      launchSteps: _stepsMotorizedTray,
    ),
    ConsoleLaunchProfile(
      id: 'cdi',
      displayName: 'Philips CD-i',
      manufacturer: 'Philips',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cd,
      supportedMedia: {PhysicalMediumKind.cd},
      mediumShape: shapeStandardCd.copyWith(
        shapeId: 'cdi_cd',
        accentColor: const Color(0xFF38BDF8),
      ),
      loadMechanism: ConsoleLoadMechanism.motorizedTray,
      mechanismSummaryFr:
          'Ouverture du tiroir motorisé Philips CD-i, pose du CD et rétraction',
      mechanismSummaryEn: 'Philips CD-i motorized tray extends, CD seats and closes',
      consoleBodyColor: Color(0xFF20242C),
      consoleTrimColor: Color(0xFF475569),
      consoleAccentColor: Color(0xFF38BDF8),
      powerLedColor: Color(0xFF22C55E),
      insertionPoint: Offset(0.5, 0.54),
      movingParts: _partsMotorizedTray,
      launchSteps: _stepsMotorizedTray,
    ),
    ConsoleLaunchProfile(
      id: 'cv',
      aliases: [
        'colecovision',
        'intv',
        'intellivision',
        'chf',
        'mo2',
        'vect',
        'vectrex',
        'a2001',
        'vc4k',
      ],
      displayName: 'Classic Cartridge Console',
      manufacturer: 'Classic Hardware',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeAtariCart.copyWith(
        shapeId: 'classic_cart',
        accentColor: const Color(0xFFF59E0B),
      ),
      loadMechanism: ConsoleLoadMechanism.topCartridgeSlot,
      mechanismSummaryFr:
          'Insertion verticale de la cartouche dans la fente supérieure',
      mechanismSummaryEn: 'Classic ROM cartridge inserts vertically into slot',
      consoleBodyColor: Color(0xFF23252B),
      consoleTrimColor: Color(0xFF525866),
      consoleAccentColor: Color(0xFFF59E0B),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.34),
      movingParts: _partsTopCartSlot,
      launchSteps: _stepsTopCartSlot,
    ),
    const ConsoleLaunchProfile(
      id: 'duck',
      aliases: ['megaduck', 'wsv', 'supervision'],
      displayName: 'Classic Handheld Cartridge',
      manufacturer: 'Classic Handheld',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cartridge,
      supportedMedia: {PhysicalMediumKind.cartridge},
      mediumShape: shapeHandheldGenericCart,
      loadMechanism: ConsoleLoadMechanism.rearHandheldSlot,
      mechanismSummaryFr:
          'Glissement de la cartouche portable dans la fente arrière',
      mechanismSummaryEn: 'Handheld cartridge slides cleanly into rear slot',
      consoleBodyColor: Color(0xFF334155),
      consoleTrimColor: Color(0xFF64748B),
      consoleAccentColor: Color(0xFF60A5FA),
      powerLedColor: Color(0xFFEF4444),
      consoleAspectRatio: 0.78,
      insertionPoint: Offset(0.5, 0.25),
      movingParts: _partsRearHandheld,
      launchSteps: _stepsRearHandheld,
    ),

    // --- Arcade Systems (absent from Cartouche) ---
    const ConsoleLaunchProfile(
      id: 'arc',
      aliases: [
        'arcade',
        'mame',
        'fbneo',
        'cps1',
        'cps2',
        'cps3',
        'naomi',
        'naomi2',
        'aw',
      ],
      displayName: 'Arcade System',
      manufacturer: 'Arcade',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.arcadeBoard,
      supportedMedia: {PhysicalMediumKind.arcadeBoard},
      mediumShape: shapeArcadeBoard,
      loadMechanism: ConsoleLoadMechanism.arcadeBoardBoot,
      mechanismSummaryFr:
          'Enfichage de la carte mère / cartouche ROM arcade sur le connecteur JAMMA',
      mechanismSummaryEn:
          'Arcade ROM PCB / cartridge seats onto JAMMA edge connector',
      consoleBodyColor: Color(0xFF1A1E28),
      consoleTrimColor: Color(0xFF3B4254),
      consoleAccentColor: Color(0xFFF59E0B),
      powerLedColor: Color(0xFF22C55E),
      insertionPoint: Offset(0.5, 0.42),
      movingParts: _partsArcadeBoard,
      launchSteps: _stepsArcadeBoard,
    ),

    // --- Home Computers (absent from Cartouche) ---
    const ConsoleLaunchProfile(
      id: 'amiga',
      aliases: [
        'ast',
        'a2',
        'c64',
        'cpc',
        'bbcmicro',
        'dos',
        'msx',
        'pc88',
        'pc98',
        'pet',
        'plus4',
        'sharpx68000',
        'vic20',
      ],
      displayName: 'Home Computer Floppy',
      manufacturer: 'Home Computer',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.floppyDisk,
      supportedMedia: {
        PhysicalMediumKind.floppyDisk,
        PhysicalMediumKind.cassette,
        PhysicalMediumKind.cd,
      },
      mediumShape: shapeFloppyDisk,
      loadMechanism: ConsoleLoadMechanism.floppyDriveSlot,
      mechanismSummaryFr:
          'Insertion de la disquette dans le lecteur avec voyant d’activité',
      mechanismSummaryEn:
          'Floppy disk glides into metal drive bay and activity LED illuminates',
      consoleBodyColor: Color(0xFFD9D5C9),
      consoleTrimColor: Color(0xFF7B786F),
      consoleAccentColor: Color(0xFF38BDF8),
      powerLedColor: Color(0xFF22C55E),
      insertionPoint: Offset(0.5, 0.56),
      movingParts: _partsFloppySlot,
      launchSteps: _stepsFloppySlot,
    ),
    const ConsoleLaunchProfile(
      id: 'zxspectrum',
      aliases: ['zx81', 'x1'],
      displayName: 'Home Computer Cassette',
      manufacturer: 'Sinclair / Sharp',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.cassette,
      supportedMedia: {PhysicalMediumKind.cassette},
      mediumShape: shapeCassette,
      loadMechanism: ConsoleLoadMechanism.cassetteDeck,
      mechanismSummaryFr:
          'Ouverture du lecteur cassette, insertion de la bande et lecture',
      mechanismSummaryEn:
          'Cassette deck opens, magnetic tape drops in and reels engage',
      consoleBodyColor: Color(0xFF1F2127),
      consoleTrimColor: Color(0xFF3E424D),
      consoleAccentColor: Color(0xFFEF4444),
      powerLedColor: Color(0xFFEF4444),
      insertionPoint: Offset(0.5, 0.46),
      movingParts: _partsCassetteDeck,
      launchSteps: _stepsCassetteDeck,
    ),

    // --- Digital-Only Platforms (absent from Cartouche) ---
    const ConsoleLaunchProfile(
      id: 'pico8',
      aliases: [
        'tic80',
        'wasm4',
        'ard',
        'uze',
        'scummvm',
        'rpgmaker',
        'palm',
        'steam',
        'gog',
        'epic',
        'amazon',
        'windows',
        'android',
      ],
      displayName: 'Digital Platform',
      manufacturer: 'Digital',
      inCartouche: false,
      defaultMedium: PhysicalMediumKind.digital,
      supportedMedia: {PhysicalMediumKind.digital},
      mediumShape: shapeDigitalBadge,
      loadMechanism: ConsoleLoadMechanism.digitalActivation,
      mechanismSummaryFr:
          'Transition numérique dédiée : matérialisation et verrouillage du module logiciel',
      mechanismSummaryEn:
          'Dedicated digital-only transition: software module materializes and locks in',
      consoleBodyColor: Color(0xFF182234),
      consoleTrimColor: Color(0xFF334155),
      consoleAccentColor: Color(0xFF38BDF8),
      powerLedColor: Color(0xFF38BDF8),
      movingParts: _partsDigitalOnly,
      launchSteps: _stepsDigitalOnly,
    ),
  ]);

  static final Map<String, ConsoleLaunchProfile> _byKey = _buildIndex();

  static Map<String, ConsoleLaunchProfile> _buildIndex() {
    final map = <String, ConsoleLaunchProfile>{};
    for (final profile in allProfiles) {
      map[profile.id.toLowerCase()] = profile;
      for (final alias in profile.aliases) {
        map[alias.toLowerCase()] = profile;
      }
    }
    return Map<String, ConsoleLaunchProfile>.unmodifiable(map);
  }

  /// Friendly display names for aliased consoles that share a mechanical
  /// template so every single platform shows its exact hardware identity.
  static const Map<String, String> exactDisplayNames = {
    '5200': 'Atari 5200',
    '7800': 'Atari 7800',
    '2600': 'Atari 2600',
    'sfc': 'Super Famicom',
    'genesis': 'Sega Genesis',
    'scd': 'Sega CD',
    'mcd': 'Sega Mega-CD',
    'mark3': 'Sega Mark III',
    'sg1k': 'Sega SG-1000',
    'tg16': 'TurboGrafx-16',
    'pce': 'PC Engine',
    'tgcd': 'TurboGrafx-CD',
    'pccd': 'PC Engine CD',
    'ngp': 'Neo Geo Pocket',
    'ngpc': 'Neo Geo Pocket Color',
    'ws': 'WonderSwan',
    'wsc': 'WonderSwan Color',
    'cv': 'ColecoVision',
    'intv': 'Intellivision',
    'chf': 'Fairchild Channel F',
    'mo2': 'Magnavox Odyssey 2',
    'vect': 'Vectrex',
    'a2001': 'Emerson Arcadia 2001',
    'vc4k': 'Interton VC 4000',
    'duck': 'Mega Duck',
    'wsv': 'Watara Supervision',
    'mame': 'M.A.M.E.',
    'fbneo': 'FinalBurn Neo',
    'cps1': 'Capcom CPS-1',
    'cps2': 'Capcom CPS-2',
    'cps3': 'Capcom CPS-3',
    'naomi': 'Sega Naomi',
    'naomi2': 'Sega Naomi 2',
    'aw': 'Atomiswave',
    'amiga': 'Commodore Amiga',
    'ast': 'Atari ST',
    'a2': 'Apple II',
    'c64': 'Commodore 64',
    'cpc': 'Amstrad CPC',
    'bbcmicro': 'BBC Micro',
    'dos': 'MS-DOS',
    'msx': 'MSX',
    'pc88': 'NEC PC-8801',
    'pc98': 'NEC PC-9801',
    'pet': 'Commodore PET',
    'plus4': 'Commodore Plus/4',
    'sharpx68000': 'Sharp X68000',
    'vic20': 'Commodore VIC-20',
    'zxspectrum': 'ZX Spectrum',
    'zx81': 'ZX81',
    'x1': 'Sharp X1',
    'pico8': 'PICO-8',
    'tic80': 'TIC-80',
    'wasm4': 'WASM-4',
    'ard': 'Arduboy',
    'uze': 'Uzebox',
    'scummvm': 'ScummVM',
    'rpgmaker': 'RPG Maker',
    'palm': 'Palm OS',
    'steam': 'Steam',
    'gog': 'GOG',
    'epic': 'Epic Games',
    'amazon': 'Amazon Games',
    'windows': 'Windows',
    'android': 'Android',
  };

  /// Returns the [ConsoleLaunchProfile] for [systemId], falling back safely to
  /// a digital-only profile only if the system is unknown.
  static ConsoleLaunchProfile profileFor(String? systemId) {
    final key = (systemId ?? '').trim().toLowerCase();
    final exact = _byKey[key];
    if (exact != null) return exact;
    return _byKey['pico8']!;
  }

  static bool hasProfile(String? systemId) =>
      _byKey.containsKey((systemId ?? '').trim().toLowerCase());

  static String displayNameFor(String? systemId, {String? fallback}) {
    final key = (systemId ?? '').trim().toLowerCase();
    return exactDisplayNames[key] ??
        _byKey[key]?.displayName ??
        (fallback?.trim().isNotEmpty == true ? fallback!.trim() : key);
  }

  /// All distinct keys explicitly mapped in this catalog (for coverage tests).
  static Set<String> get coveredSystemKeys => Set<String>.unmodifiable(_byKey.keys);

  /// The 19 canonical Cartouche consoles.
  static List<ConsoleLaunchProfile> get cartoucheConsoles =>
      allProfiles.where((p) => p.inCartouche).toList(growable: false);

  /// All RewindBox console profiles absent from Cartouche.
  static List<ConsoleLaunchProfile> get rewindBoxOnlyProfiles =>
      allProfiles.where((p) => !p.inCartouche).toList(growable: false);
}
