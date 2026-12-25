import 'dart:math' as math;
import 'dart:ui' show Offset, Path, PathFillType, Rect, Size;

import 'package:flutter/foundation.dart' show immutable;

import 'package:neostation/services/game_box/game_box_profile.dart';
import 'package:neostation/services/physical_media/physical_media_catalog.dart';
import 'package:neostation/services/physical_media/physical_media_resolver.dart';

/// Authentic physical silhouette family of a game medium.
enum SupportContourKind {
  opticalDisc,
  umd,
  n3dsCard,
  dsCard,
  switchCard,
  vitaCard,
  gbCart,
  gbcCart,
  gbaCart,
  archedCart,
  nesCart,
  rectCart,
  huCard,
  floppy,
  cassette,
}

/// Functional role of an extruded side-wall segment on a physical medium.
enum SupportEdgeRole {
  rim,
  innerHole,
  top,
  bottomConnector,
  left,
  right,
  tab,
  arch,
  chamfer,
  side,
}

/// One clockwise segment of a 2D silhouette contour in millimetres (`y` down,
/// centred on `(0, 0)`). [normalA] and [normalB] carry smooth unit normals
/// for curved runs (arcs, arches, optical rims) so adjacent facets shade as
/// one continuous surface.
@immutable
class SupportContourSegment {
  const SupportContourSegment({
    required this.a,
    required this.b,
    required this.role,
    this.normalA,
    this.normalB,
    this.kind = 'side',
  });

  final Offset a;
  final Offset b;
  final Offset? normalA;
  final Offset? normalB;
  final SupportEdgeRole role;
  final String kind;
}

/// Single source of truth for a physical medium's 2D outline, clip [Path]
/// (with optional optical center hole), 3D side-wall extrusion segments, and
/// exact hit-test geometry.
@immutable
class SupportSilhouette {
  const SupportSilhouette._({
    required this.contourKind,
    required this.widthMm,
    required this.heightMm,
    required this.thicknessMm,
    required this.cornerRadiusMm,
    required this.holeDiameterMm,
    required this.outlinePoints,
    required this.outerSegments,
    required this.innerHoleSegments,
  });

  final SupportContourKind contourKind;
  final double widthMm;
  final double heightMm;
  final double thicknessMm;
  final double cornerRadiusMm;

  /// Diameter of the optical disc spindle hole in mm (0 for non-optical media).
  final double holeDiameterMm;

  /// Clockwise outer contour points in mm, centred on `(0, 0)`, `y` down.
  final List<Offset> outlinePoints;

  /// Clockwise outer perimeter segments (for extrusion into `support.side*`
  /// or `support.rim*`).
  final List<SupportContourSegment> outerSegments;

  /// Counter-clockwise inner spindle hole segments for optical discs
  /// (for extrusion into `support.hole*`, normals facing inward into the hole).
  final List<SupportContourSegment> innerHoleSegments;

  bool get isOpticalDisc => contourKind == SupportContourKind.opticalDisc;
  bool get isUmd => contourKind == SupportContourKind.umd;
  bool get hasVisibleBottomPins =>
      contourKind == SupportContourKind.gbCart ||
      contourKind == SupportContourKind.gbcCart ||
      contourKind == SupportContourKind.gbaCart ||
      contourKind == SupportContourKind.huCard;

  /// Fraction of the disc diameter occupied by its center spindle hole.
  double get holeFraction =>
      isOpticalDisc && widthMm > 0 ? (holeDiameterMm / widthMm).clamp(0.05, 0.35).toDouble() : 0.0;

  /// Resolves the exact authentic silhouette for [profile] / [media] scaled
  /// to the fitted dimensions ([widthMm] × [heightMm] × [thicknessMm]).
  factory SupportSilhouette.resolve({
    required GameBoxProfile profile,
    PhysicalMediaIdentity? media,
    required double widthMm,
    required double heightMm,
    required double thicknessMm,
    required double cornerRadiusMm,
    int curveSegments = 8,
  }) {
    final kind = resolveContourKind(profile: profile, media: media);
    final r = cornerRadiusMm.clamp(0.0, math.min(widthMm, heightMm) / 2).toDouble();
    final seg = math.max(1, curveSegments);

    double holeMm = 0;
    if (kind == SupportContourKind.opticalDisc) {
      final disc = profile.disc;
      final baseDiameter = (disc?.diameter ?? widthMm);
      final baseHole = disc?.hole ?? 15.0;
      holeMm = baseDiameter > 0 ? baseHole * widthMm / baseDiameter : 15.0;
      holeMm = holeMm.clamp(0.0, widthMm * 0.35).toDouble();
    }

    final outer = <SupportContourSegment>[];
    final inner = <SupportContourSegment>[];

    switch (kind) {
      case SupportContourKind.opticalDisc:
        final rimCount = seg >= 8 ? 48 : 16;
        final radius = widthMm / 2;
        _appendArc(
          outer,
          centre: Offset.zero,
          radius: radius,
          start: 0,
          end: 2 * math.pi,
          segments: rimCount,
          role: SupportEdgeRole.rim,
          kind: 'rim',
        );
        if (holeMm > 1.0) {
          final holeCount = seg >= 8 ? 24 : 12;
          _appendArc(
            inner,
            centre: Offset.zero,
            radius: holeMm / 2,
            start: 2 * math.pi,
            end: 0,
            segments: holeCount,
            role: SupportEdgeRole.innerHole,
            kind: 'hole',
            inwardNormals: true,
          );
        }
        break;
      case SupportContourKind.umd:
        _buildUmd(outer, widthMm, heightMm, r, seg);
        break;
      case SupportContourKind.n3dsCard:
        _build3dsCard(outer, widthMm, heightMm, r, seg);
        break;
      case SupportContourKind.dsCard:
        _buildDsCard(outer, widthMm, heightMm, r, seg);
        break;
      case SupportContourKind.switchCard:
        _buildSwitchCard(outer, widthMm, heightMm, r, seg);
        break;
      case SupportContourKind.vitaCard:
        _buildVitaCard(outer, widthMm, heightMm, r, seg);
        break;
      case SupportContourKind.gbCart:
      case SupportContourKind.gbcCart:
        _buildGbCart(outer, widthMm, heightMm, r, seg, domeTop: kind == SupportContourKind.gbcCart);
        break;
      case SupportContourKind.gbaCart:
        _buildGbaCart(outer, widthMm, heightMm, r, seg);
        break;
      case SupportContourKind.archedCart:
        _buildArchedCart(outer, widthMm, heightMm, r, seg);
        break;
      case SupportContourKind.nesCart:
        _buildNesCart(outer, widthMm, heightMm, r, seg);
        break;
      case SupportContourKind.huCard:
      case SupportContourKind.rectCart:
        _buildRoundedRect(outer, widthMm, heightMm, r, seg, bottomRole: SupportEdgeRole.bottomConnector);
        break;
      case SupportContourKind.floppy:
        _buildFloppy(outer, widthMm, heightMm, r, seg);
        break;
      case SupportContourKind.cassette:
        _buildCassette(outer, widthMm, heightMm, r, seg);
        break;
    }

    final points = <Offset>[for (final s in outer) s.a];
    return SupportSilhouette._(
      contourKind: kind,
      widthMm: widthMm,
      heightMm: heightMm,
      thicknessMm: thicknessMm,
      cornerRadiusMm: r,
      holeDiameterMm: holeMm,
      outlinePoints: points,
      outerSegments: outer,
      innerHoleSegments: inner,
    );
  }

  /// Determines the authentic contour family from [media] and [profile].
  static SupportContourKind resolveContourKind({
    required GameBoxProfile profile,
    PhysicalMediaIdentity? media,
  }) {
    if (media != null) {
      final kind = media.mediumKind;
      final shape = media.mediumShape;
      final sid = shape.shapeId.toLowerCase();
      final cid = media.consoleProfile.id.toLowerCase();

      if (kind.isOpticalDisc) return SupportContourKind.opticalDisc;
      if (kind == PhysicalMediumKind.umd || sid == 'psp_umd_shell') {
        return SupportContourKind.umd;
      }
      if (kind == PhysicalMediumKind.huCard || sid == 'hucard') {
        return SupportContourKind.huCard;
      }
      if (kind == PhysicalMediumKind.floppyDisk || sid == 'floppy_35') {
        return SupportContourKind.floppy;
      }
      if (kind == PhysicalMediumKind.cassette || sid == 'cassette') {
        return SupportContourKind.cassette;
      }
      if (sid == 'n3ds_card' || shape.rightLockTab || cid == '3ds') {
        return SupportContourKind.n3dsCard;
      }
      if (sid == 'nds_card' || cid == 'ds' || cid == 'nds') {
        return SupportContourKind.dsCard;
      }
      if (sid == 'switch_card' || sid == 'switch2_card' || cid == 'switch' || cid == 'switch2') {
        return SupportContourKind.switchCard;
      }
      if (sid == 'vita_card' || cid == 'vita' || cid == 'psvita') {
        return SupportContourKind.vitaCard;
      }
      if (sid == 'gba_cart' || cid == 'gba') {
        return SupportContourKind.gbaCart;
      }
      if (sid == 'gbc_cart' || cid == 'gbc') {
        return SupportContourKind.gbcCart;
      }
      if (sid == 'gb_cart' || cid == 'gb' || shape.cutCorner) {
        return SupportContourKind.gbCart;
      }
      if (sid == 'nes_cart' || cid == 'nes') {
        return SupportContourKind.nesCart;
      }
      if (shape.topArch ||
          sid == 'n64_cart' ||
          sid == 'snes_cart_pal' ||
          sid == 'md_cart' ||
          sid == '32x_cart' ||
          sid == 'gg_cart') {
        return SupportContourKind.archedCart;
      }
      return SupportContourKind.rectCart;
    }

    switch (profile.support) {
      case GameBoxSupportKind.disc:
      case GameBoxSupportKind.miniDisc:
        return SupportContourKind.opticalDisc;
      case GameBoxSupportKind.umd:
        return SupportContourKind.umd;
      case GameBoxSupportKind.hucard:
        return SupportContourKind.huCard;
      case GameBoxSupportKind.floppy:
        return SupportContourKind.floppy;
      case GameBoxSupportKind.cassette:
        return SupportContourKind.cassette;
      case GameBoxSupportKind.cartridge:
      case GameBoxSupportKind.card:
        final cid = (profile.cartridge?.id ?? profile.id).toLowerCase();
        if (cid == '3ds') return SupportContourKind.n3dsCard;
        if (cid == 'ds' || cid == 'nds') return SupportContourKind.dsCard;
        if (cid == 'switch' || cid == 'switch2') return SupportContourKind.switchCard;
        if (cid == 'vita' || cid == 'psvita') return SupportContourKind.vitaCard;
        if (cid == 'gba') return SupportContourKind.gbaCart;
        if (cid == 'gbc') return SupportContourKind.gbcCart;
        if (cid == 'gb' || (profile.cartridge?.cutCorner ?? false)) {
          return SupportContourKind.gbCart;
        }
        if (cid == 'nes') return SupportContourKind.nesCart;
        if (cid == 'n64' || cid == 'snes' || cid == 'sfc' || cid == 'md' || cid == 'gg' || cid == '32x') {
          return SupportContourKind.archedCart;
        }
        return SupportContourKind.rectCart;
      case GameBoxSupportKind.none:
        return SupportContourKind.rectCart;
    }
  }

  /// Builds the exact Flutter [Path] matching this silhouette in a [size]
  /// viewport. Set [mirroredX] to `true` for the back face (viewed from behind
  /// so tabs, arches, and chamfers stay locked to the 3D side walls).
  Path buildClipPath(
    Size size, {
    bool mirroredX = false,
    bool includeCenterHole = true,
  }) {
    final path = Path();
    if (size.width <= 0 || size.height <= 0 || widthMm <= 0 || heightMm <= 0) {
      return path;
    }
    if (isOpticalDisc) {
      final center = size.center(Offset.zero);
      final radius = size.shortestSide / 2;
      path.addOval(Rect.fromCircle(center: center, radius: radius));
      if (includeCenterHole && holeFraction > 0.01) {
        path
          ..fillType = PathFillType.evenOdd
          ..addOval(Rect.fromCircle(center: center, radius: radius * holeFraction));
      }
      return path;
    }
    if (outlinePoints.isEmpty) return path;
    final sx = size.width / widthMm;
    final sy = size.height / heightMm;
    Offset map(Offset p) => Offset(
          (mirroredX ? (widthMm / 2 - p.x) : (p.x + widthMm / 2)) * sx,
          (p.y + heightMm / 2) * sy,
        );
    final first = map(outlinePoints.first);
    path.moveTo(first.dx, first.dy);
    for (var i = 1; i < outlinePoints.length; i++) {
      final pt = map(outlinePoints[i]);
      path.lineTo(pt.dx, pt.dy);
    }
    path.close();
    return path;
  }

  /// Exact normalized hit-test (`nx`, `ny` in `0..1`). For optical discs, the
  /// spindle center remains tappable so grabbing the disc feels effortless.
  bool containsNormalized(double nx, double ny, {bool mirroredX = false}) {
    if (nx < 0 || nx > 1 || ny < 0 || ny > 1) return false;
    if (isOpticalDisc) {
      final dx = nx - 0.5;
      final dy = ny - 0.5;
      return dx * dx + dy * dy <= 0.25;
    }
    final x = mirroredX ? (0.5 - nx) * widthMm : (nx - 0.5) * widthMm;
    final y = (ny - 0.5) * heightMm;
    final pts = outlinePoints;
    var inside = false;
    for (var i = 0, j = pts.length - 1; i < pts.length; j = i++) {
      final a = pts[i], b = pts[j];
      if ((a.dy > y) != (b.dy > y) &&
          x < (b.dx - a.dx) * (y - a.dy) / (b.dy - a.dy) + a.dx) {
        inside = !inside;
      }
    }
    return inside;
  }

  // Contour builders (clockwise in y-down mm coords centred on 0,0) ---------

  static void _addLine(
    List<SupportContourSegment> out,
    Offset a,
    Offset b, {
    SupportEdgeRole role = SupportEdgeRole.side,
    String kind = 'side',
  }) {
    if ((b - a).distance < 1e-5) return;
    out.add(SupportContourSegment(a: a, b: b, role: role, kind: kind));
  }

  static void _appendArc(
    List<SupportContourSegment> out, {
    required Offset centre,
    required double radius,
    required double start,
    required double end,
    required int segments,
    SupportEdgeRole role = SupportEdgeRole.side,
    String kind = 'side',
    bool inwardNormals = false,
  }) {
    if (radius < 1e-4) return;
    final count = math.max(1, segments);
    final sign = inwardNormals ? -1.0 : 1.0;
    for (var i = 0; i < count; i++) {
      final a = start + (end - start) * i / count;
      final b = start + (end - start) * (i + 1) / count;
      final pa = centre + Offset(math.cos(a), math.sin(a)) * radius;
      final pb = centre + Offset(math.cos(b), math.sin(b)) * radius;
      if ((pb - pa).distance < 1e-5) continue;
      out.add(SupportContourSegment(
        a: pa,
        b: pb,
        normalA: Offset(math.cos(a) * sign, math.sin(a) * sign),
        normalB: Offset(math.cos(b) * sign, math.sin(b) * sign),
        role: role,
        kind: kind,
      ));
    }
  }

  static void _buildRoundedRect(
    List<SupportContourSegment> out,
    double w,
    double h,
    double r,
    int seg, {
    SupportEdgeRole topRole = SupportEdgeRole.top,
    SupportEdgeRole bottomRole = SupportEdgeRole.bottomConnector,
  }) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final rr = r > 0.05 ? math.min(r, math.min(w, h) * 0.45) : 0.0;
    _addLine(out, Offset(l + rr, t), Offset(rt - rr, t), role: topRole);
    if (rr > 0) _appendArc(out, centre: Offset(rt - rr, t + rr), radius: rr, start: 1.5 * math.pi, end: 2 * math.pi, segments: seg);
    _addLine(out, Offset(rt, t + rr), Offset(rt, b - rr), role: SupportEdgeRole.right);
    if (rr > 0) _appendArc(out, centre: Offset(rt - rr, b - rr), radius: rr, start: 0, end: 0.5 * math.pi, segments: seg);
    _addLine(out, Offset(rt - rr, b), Offset(l + rr, b), role: bottomRole);
    if (rr > 0) _appendArc(out, centre: Offset(l + rr, b - rr), radius: rr, start: 0.5 * math.pi, end: math.pi, segments: seg);
    _addLine(out, Offset(l, b - rr), Offset(l, t + rr), role: SupportEdgeRole.left);
    if (rr > 0) _appendArc(out, centre: Offset(l + rr, t + rr), radius: rr, start: math.pi, end: 1.5 * math.pi, segments: seg);
  }

  /// Sony PSP UMD: exact D-shaped translucent shell — semicircular top arch
  /// hugging the 60 mm disc, straight lower flanks, rounded bottom corners,
  /// flat base.
  static void _buildUmd(List<SupportContourSegment> out, double w, double h, double r, int seg) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final archR = w / 2;
    final archCenterY = t + archR;
    final maxBotR = math.max(0.0, b - archCenterY);
    final botR = (r > 0.2 ? math.min(r, w * 0.12) : w * 0.08).clamp(0.0, maxBotR).toDouble();
    final archSegs = math.max(12, seg * 3);
    _appendArc(
      out,
      centre: Offset(0, archCenterY),
      radius: archR,
      start: math.pi,
      end: 2 * math.pi,
      segments: archSegs,
      role: SupportEdgeRole.arch,
    );
    _addLine(out, Offset(rt, archCenterY), Offset(rt, b - botR), role: SupportEdgeRole.right);
    if (botR > 0.05) {
      _appendArc(out, centre: Offset(rt - botR, b - botR), radius: botR, start: 0, end: 0.5 * math.pi, segments: seg);
    }
    _addLine(out, Offset(rt - botR, b), Offset(l + botR, b), role: SupportEdgeRole.side);
    if (botR > 0.05) {
      _appendArc(out, centre: Offset(l + botR, b - botR), radius: botR, start: 0.5 * math.pi, end: math.pi, segments: seg);
    }
    _addLine(out, Offset(l, b - botR), Offset(l, archCenterY), role: SupportEdgeRole.left);
  }

  /// Nintendo 3DS game card: main 33 mm body, top-right asymmetric lock tab
  /// (+2 mm), subtle bottom-left insertion chamfer.
  static void _build3dsCard(List<SupportContourSegment> out, double w, double h, double r, int seg) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final tabW = w * 0.062; // ~2.17 mm on 35 mm card
    final bodyRt = rt - tabW;
    final tabTop = t + h * 0.025;
    final tabBot = t + h * 0.16;
    final rr = r.clamp(0.4, math.min(w, h) * 0.08).toDouble();
    final tabR = math.min(rr * 0.5, tabW * 0.35);
    final cham = math.max(rr, math.min(w, h) * 0.072);

    _addLine(out, Offset(l + rr, t), Offset(bodyRt - rr * 0.7, t), role: SupportEdgeRole.top);
    _addLine(out, Offset(bodyRt - rr * 0.7, t), Offset(bodyRt, tabTop), role: SupportEdgeRole.tab);
    _addLine(out, Offset(bodyRt, tabTop), Offset(rt - tabR, tabTop), role: SupportEdgeRole.tab);
    if (tabR > 0.05) {
      _appendArc(
        out,
        centre: Offset(rt - tabR, tabTop + tabR),
        radius: tabR,
        start: 1.5 * math.pi,
        end: 2 * math.pi,
        segments: math.max(2, seg ~/ 2),
        role: SupportEdgeRole.tab,
      );
    }
    _addLine(out, Offset(rt, tabTop + tabR), Offset(rt, tabBot - tabR), role: SupportEdgeRole.tab);
    if (tabR > 0.05) {
      _appendArc(
        out,
        centre: Offset(rt - tabR, tabBot - tabR),
        radius: tabR,
        start: 0,
        end: 0.5 * math.pi,
        segments: math.max(2, seg ~/ 2),
        role: SupportEdgeRole.tab,
      );
    }
    _addLine(out, Offset(rt - tabR, tabBot), Offset(bodyRt, tabBot), role: SupportEdgeRole.tab);
    _addLine(out, Offset(bodyRt, tabBot), Offset(bodyRt, b - rr), role: SupportEdgeRole.right);
    _appendArc(out, centre: Offset(bodyRt - rr, b - rr), radius: rr, start: 0, end: 0.5 * math.pi, segments: seg);
    _addLine(out, Offset(bodyRt - rr, b), Offset(l + cham, b), role: SupportEdgeRole.bottomConnector);
    _addLine(out, Offset(l + cham, b), Offset(l, b - cham), role: SupportEdgeRole.chamfer);
    _addLine(out, Offset(l, b - cham), Offset(l, t + rr), role: SupportEdgeRole.left);
    _appendArc(out, centre: Offset(l + rr, t + rr), radius: rr, start: math.pi, end: 1.5 * math.pi, segments: seg);
  }

  /// Nintendo DS game card: compact rounded square with bottom-left chamfer.
  static void _buildDsCard(List<SupportContourSegment> out, double w, double h, double r, int seg) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final rr = r.clamp(0.4, math.min(w, h) * 0.08).toDouble();
    final cham = math.max(rr, math.min(w, h) * 0.072);
    _addLine(out, Offset(l + rr, t), Offset(rt - rr, t), role: SupportEdgeRole.top);
    _appendArc(out, centre: Offset(rt - rr, t + rr), radius: rr, start: 1.5 * math.pi, end: 2 * math.pi, segments: seg);
    _addLine(out, Offset(rt, t + rr), Offset(rt, b - rr), role: SupportEdgeRole.right);
    _appendArc(out, centre: Offset(rt - rr, b - rr), radius: rr, start: 0, end: 0.5 * math.pi, segments: seg);
    _addLine(out, Offset(rt - rr, b), Offset(l + cham, b), role: SupportEdgeRole.bottomConnector);
    _addLine(out, Offset(l + cham, b), Offset(l, b - cham), role: SupportEdgeRole.chamfer);
    _addLine(out, Offset(l, b - cham), Offset(l, t + rr), role: SupportEdgeRole.left);
    _appendArc(out, centre: Offset(l + rr, t + rr), radius: rr, start: math.pi, end: 1.5 * math.pi, segments: seg);
  }

  /// Nintendo Switch / Switch 2 game card: slim profile with top-right lock notch.
  static void _buildSwitchCard(List<SupportContourSegment> out, double w, double h, double r, int seg) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final rr = r.clamp(0.3, math.min(w, h) * 0.08).toDouble();
    final notchW = w * 0.045;
    final notchTop = t + h * 0.14;
    final notchBot = t + h * 0.24;
    _addLine(out, Offset(l + rr, t), Offset(rt - rr, t), role: SupportEdgeRole.top);
    _appendArc(out, centre: Offset(rt - rr, t + rr), radius: rr, start: 1.5 * math.pi, end: 2 * math.pi, segments: seg);
    _addLine(out, Offset(rt, t + rr), Offset(rt, notchTop), role: SupportEdgeRole.right);
    _addLine(out, Offset(rt, notchTop), Offset(rt - notchW, notchTop + notchW * 0.6), role: SupportEdgeRole.tab);
    _addLine(out, Offset(rt - notchW, notchTop + notchW * 0.6), Offset(rt - notchW, notchBot - notchW * 0.6), role: SupportEdgeRole.tab);
    _addLine(out, Offset(rt - notchW, notchBot - notchW * 0.6), Offset(rt, notchBot), role: SupportEdgeRole.tab);
    _addLine(out, Offset(rt, notchBot), Offset(rt, b - rr), role: SupportEdgeRole.right);
    _appendArc(out, centre: Offset(rt - rr, b - rr), radius: rr, start: 0, end: 0.5 * math.pi, segments: seg);
    _addLine(out, Offset(rt - rr, b), Offset(l + rr, b), role: SupportEdgeRole.bottomConnector);
    _appendArc(out, centre: Offset(l + rr, b - rr), radius: rr, start: 0.5 * math.pi, end: math.pi, segments: seg);
    _addLine(out, Offset(l, b - rr), Offset(l, t + rr), role: SupportEdgeRole.left);
    _appendArc(out, centre: Offset(l + rr, t + rr), radius: rr, start: math.pi, end: 1.5 * math.pi, segments: seg);
  }

  /// PlayStation Vita card: rounded compact shell with top chamfer notch.
  static void _buildVitaCard(List<SupportContourSegment> out, double w, double h, double r, int seg) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final rr = r.clamp(0.4, math.min(w, h) * 0.12).toDouble();
    final cham = math.max(rr * 1.1, w * 0.08);
    _addLine(out, Offset(l + rr, t), Offset(rt - cham, t), role: SupportEdgeRole.top);
    _addLine(out, Offset(rt - cham, t), Offset(rt, t + cham), role: SupportEdgeRole.chamfer);
    _addLine(out, Offset(rt, t + cham), Offset(rt, b - rr), role: SupportEdgeRole.right);
    _appendArc(out, centre: Offset(rt - rr, b - rr), radius: rr, start: 0, end: 0.5 * math.pi, segments: seg);
    _addLine(out, Offset(rt - rr, b), Offset(l + rr, b), role: SupportEdgeRole.bottomConnector);
    _appendArc(out, centre: Offset(l + rr, b - rr), radius: rr, start: 0.5 * math.pi, end: math.pi, segments: seg);
    _addLine(out, Offset(l, b - rr), Offset(l, t + rr), role: SupportEdgeRole.left);
    _appendArc(out, centre: Offset(l + rr, t + rr), radius: rr, start: math.pi, end: 1.5 * math.pi, segments: seg);
  }

  /// Game Boy / Game Boy Color cartridge: authentic **top-right 45° power-switch
  /// notch** (`normal.x > 0, normal.y < 0`), consistent on front, back, and 3D sides.
  static void _buildGbCart(
    List<SupportContourSegment> out,
    double w,
    double h,
    double r,
    int seg, {
    required bool domeTop,
  }) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final rr = r.clamp(0.3, math.min(w, h) * 0.08).toDouble();
    final cut = math.max(rr, w * 0.12);
    if (domeTop) {
      final domeSegs = math.max(6, seg);
      final x0 = l + rr;
      final x1 = rt - cut;
      final archRise = h * 0.028;
      _appendQuadratic(
        out,
        Offset(x0, t + archRise),
        Offset((x0 + x1) / 2, t - archRise * 0.6),
        Offset(x1, t + archRise * 0.5),
        domeSegs,
        role: SupportEdgeRole.arch,
      );
      _addLine(out, Offset(x1, t + archRise * 0.5), Offset(rt, t + cut), role: SupportEdgeRole.chamfer);
    } else {
      _addLine(out, Offset(l + rr, t), Offset(rt - cut, t), role: SupportEdgeRole.top);
      _addLine(out, Offset(rt - cut, t), Offset(rt, t + cut), role: SupportEdgeRole.chamfer);
    }
    _addLine(out, Offset(rt, t + cut), Offset(rt, b - rr), role: SupportEdgeRole.right);
    _appendArc(out, centre: Offset(rt - rr, b - rr), radius: rr, start: 0, end: 0.5 * math.pi, segments: seg);
    _addLine(out, Offset(rt - rr, b), Offset(l + rr, b), role: SupportEdgeRole.bottomConnector);
    _appendArc(out, centre: Offset(l + rr, b - rr), radius: rr, start: 0.5 * math.pi, end: math.pi, segments: seg);
    _addLine(out, Offset(l, b - rr), Offset(l, t + rr + (domeTop ? h * 0.028 : 0)), role: SupportEdgeRole.left);
    if (domeTop) {
      _addLine(out, Offset(l, t + rr + h * 0.028), Offset(l + rr, t + h * 0.028), role: SupportEdgeRole.top);
    } else {
      _appendArc(out, centre: Offset(l + rr, t + rr), radius: rr, start: math.pi, end: 1.5 * math.pi, segments: seg);
    }
  }

  /// Game Boy Advance cartridge: wider upper grip lip flaring out ~3.5% on each side.
  static void _buildGbaCart(List<SupportContourSegment> out, double w, double h, double r, int seg) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final rr = r.clamp(0.4, h * 0.14).toDouble();
    final lip = w * 0.036;
    final lipY = t + h * 0.24;
    final bodyL = l + lip, bodyRt = rt - lip;
    final archRise = h * 0.04;
    _appendQuadratic(
      out,
      Offset(l + rr * 0.8, t + archRise),
      Offset(0, t - archRise * 0.2),
      Offset(rt - rr * 0.8, t + archRise),
      math.max(6, seg),
      role: SupportEdgeRole.arch,
    );
    _addLine(out, Offset(rt - rr * 0.8, t + archRise), Offset(rt, t + archRise + rr * 0.7), role: SupportEdgeRole.top);
    _addLine(out, Offset(rt, t + archRise + rr * 0.7), Offset(rt, lipY), role: SupportEdgeRole.right);
    _addLine(out, Offset(rt, lipY), Offset(bodyRt, lipY + h * 0.05), role: SupportEdgeRole.side);
    _addLine(out, Offset(bodyRt, lipY + h * 0.05), Offset(bodyRt, b - rr), role: SupportEdgeRole.right);
    _appendArc(out, centre: Offset(bodyRt - rr, b - rr), radius: rr, start: 0, end: 0.5 * math.pi, segments: seg);
    _addLine(out, Offset(bodyRt - rr, b), Offset(bodyL + rr, b), role: SupportEdgeRole.bottomConnector);
    _appendArc(out, centre: Offset(bodyL + rr, b - rr), radius: rr, start: 0.5 * math.pi, end: math.pi, segments: seg);
    _addLine(out, Offset(bodyL, b - rr), Offset(bodyL, lipY + h * 0.05), role: SupportEdgeRole.left);
    _addLine(out, Offset(bodyL, lipY + h * 0.05), Offset(l, lipY), role: SupportEdgeRole.side);
    _addLine(out, Offset(l, lipY), Offset(l, t + archRise + rr * 0.7), role: SupportEdgeRole.left);
    _addLine(out, Offset(l, t + archRise + rr * 0.7), Offset(l + rr * 0.8, t + archRise), role: SupportEdgeRole.top);
  }

  /// Arched top cartridge (N64 Game Pak, PAL SNES / SFC, Mega Drive, 32X, GG).
  static void _buildArchedCart(List<SupportContourSegment> out, double w, double h, double r, int seg) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final rr = r.clamp(0.5, math.min(w, h) * 0.14).toDouble();
    final archDrop = math.min(h * 0.14, w * 0.09);
    final archSegs = math.max(8, seg * 2);
    _appendQuadratic(
      out,
      Offset(l, t + archDrop),
      Offset(0, t - archDrop * 0.28),
      Offset(rt, t + archDrop),
      archSegs,
      role: SupportEdgeRole.arch,
    );
    _addLine(out, Offset(rt, t + archDrop), Offset(rt, b - rr), role: SupportEdgeRole.right);
    _appendArc(out, centre: Offset(rt - rr, b - rr), radius: rr, start: 0, end: 0.5 * math.pi, segments: seg);
    _addLine(out, Offset(rt - rr, b), Offset(l + rr, b), role: SupportEdgeRole.bottomConnector);
    _appendArc(out, centre: Offset(l + rr, b - rr), radius: rr, start: 0.5 * math.pi, end: math.pi, segments: seg);
    _addLine(out, Offset(l, b - rr), Offset(l, t + archDrop), role: SupportEdgeRole.left);
  }

  /// NES Game Pak: wide main body stepping inward to a narrower ZIF connector neck.
  static void _buildNesCart(List<SupportContourSegment> out, double w, double h, double r, int seg) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final rr = r.clamp(0.3, w * 0.06).toDouble();
    final stepY = b - h * 0.15;
    final stepIn = w * 0.075;
    _addLine(out, Offset(l + rr, t), Offset(rt - rr, t), role: SupportEdgeRole.top);
    _appendArc(out, centre: Offset(rt - rr, t + rr), radius: rr, start: 1.5 * math.pi, end: 2 * math.pi, segments: seg);
    _addLine(out, Offset(rt, t + rr), Offset(rt, stepY - rr * 0.5), role: SupportEdgeRole.right);
    _addLine(out, Offset(rt, stepY - rr * 0.5), Offset(rt - stepIn, stepY), role: SupportEdgeRole.side);
    _addLine(out, Offset(rt - stepIn, stepY), Offset(rt - stepIn, b - rr * 0.5), role: SupportEdgeRole.right);
    _addLine(out, Offset(rt - stepIn, b - rr * 0.5), Offset(l + stepIn, b - rr * 0.5), role: SupportEdgeRole.bottomConnector);
    _addLine(out, Offset(l + stepIn, b - rr * 0.5), Offset(l + stepIn, stepY), role: SupportEdgeRole.left);
    _addLine(out, Offset(l + stepIn, stepY), Offset(l, stepY - rr * 0.5), role: SupportEdgeRole.side);
    _addLine(out, Offset(l, stepY - rr * 0.5), Offset(l, t + rr), role: SupportEdgeRole.left);
    _appendArc(out, centre: Offset(l + rr, t + rr), radius: rr, start: math.pi, end: 1.5 * math.pi, segments: seg);
  }

  /// 3.5" floppy disk: beveled top-right corner at 45°.
  static void _buildFloppy(List<SupportContourSegment> out, double w, double h, double r, int seg) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final rr = r.clamp(0.3, w * 0.04).toDouble();
    final bevel = w * 0.065;
    _addLine(out, Offset(l + rr, t), Offset(rt - bevel, t), role: SupportEdgeRole.top);
    _addLine(out, Offset(rt - bevel, t), Offset(rt, t + bevel), role: SupportEdgeRole.chamfer);
    _addLine(out, Offset(rt, t + bevel), Offset(rt, b - rr), role: SupportEdgeRole.right);
    _appendArc(out, centre: Offset(rt - rr, b - rr), radius: rr, start: 0, end: 0.5 * math.pi, segments: seg);
    _addLine(out, Offset(rt - rr, b), Offset(l + rr, b), role: SupportEdgeRole.side);
    _appendArc(out, centre: Offset(l + rr, b - rr), radius: rr, start: 0.5 * math.pi, end: math.pi, segments: seg);
    _addLine(out, Offset(l, b - rr), Offset(l, t + rr), role: SupportEdgeRole.left);
    _appendArc(out, centre: Offset(l + rr, t + rr), radius: rr, start: math.pi, end: 1.5 * math.pi, segments: seg);
  }

  /// Compact audio/data cassette: rectangular shell with bottom head trapezoid.
  static void _buildCassette(List<SupportContourSegment> out, double w, double h, double r, int seg) {
    final l = -w / 2, t = -h / 2, rt = w / 2, b = h / 2;
    final rr = r.clamp(0.4, w * 0.05).toDouble();
    final trapH = h * 0.065;
    final bodyB = b - trapH;
    _addLine(out, Offset(l + rr, t), Offset(rt - rr, t), role: SupportEdgeRole.top);
    _appendArc(out, centre: Offset(rt - rr, t + rr), radius: rr, start: 1.5 * math.pi, end: 2 * math.pi, segments: seg);
    _addLine(out, Offset(rt, t + rr), Offset(rt, bodyB - rr), role: SupportEdgeRole.right);
    _appendArc(out, centre: Offset(rt - rr, bodyB - rr), radius: rr, start: 0, end: 0.5 * math.pi, segments: seg);
    _addLine(out, Offset(rt - rr, bodyB), Offset(w * 0.34, bodyB), role: SupportEdgeRole.side);
    _addLine(out, Offset(w * 0.34, bodyB), Offset(w * 0.28, b), role: SupportEdgeRole.side);
    _addLine(out, Offset(w * 0.28, b), Offset(-w * 0.28, b), role: SupportEdgeRole.side);
    _addLine(out, Offset(-w * 0.28, b), Offset(-w * 0.34, bodyB), role: SupportEdgeRole.side);
    _addLine(out, Offset(-w * 0.34, bodyB), Offset(l + rr, bodyB), role: SupportEdgeRole.side);
    _appendArc(out, centre: Offset(l + rr, bodyB - rr), radius: rr, start: 0.5 * math.pi, end: math.pi, segments: seg);
    _addLine(out, Offset(l, bodyB - rr), Offset(l, t + rr), role: SupportEdgeRole.left);
    _appendArc(out, centre: Offset(l + rr, t + rr), radius: rr, start: math.pi, end: 1.5 * math.pi, segments: seg);
  }

  /// Appends a smooth quadratic Bezier curve with exact outward unit normals
  /// derived from the curve derivative (for clockwise y-down contours).
  static void _appendQuadratic(
    List<SupportContourSegment> out,
    Offset p0,
    Offset p1,
    Offset p2,
    int segments, {
    required SupportEdgeRole role,
  }) {
    final count = math.max(1, segments);
    Offset eval(double t) {
      final mt = 1 - t;
      return p0 * (mt * mt) + p1 * (2 * mt * t) + p2 * (t * t);
    }

    Offset normal(double t) {
      final d = (p1 - p0) * (2 * (1 - t)) + (p2 - p1) * (2 * t);
      final len = d.distance;
      if (len < 1e-6) return const Offset(0, -1);
      final ux = d.dx / len, uy = d.dy / len;
      return Offset(uy, -ux);
    }

    for (var i = 0; i < count; i++) {
      final t0 = i / count;
      final t1 = (i + 1) / count;
      final a = eval(t0);
      final b = eval(t1);
      if ((b - a).distance < 1e-5) continue;
      out.add(SupportContourSegment(
        a: a,
        b: b,
        normalA: normal(t0),
        normalB: normal(t1),
        role: role,
      ));
    }
  }
}
