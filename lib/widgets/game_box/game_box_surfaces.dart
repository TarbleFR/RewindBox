import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:neostation/services/game_box/game_box_profile.dart';
import 'package:neostation/services/physical_media/physical_media_catalog.dart';
import 'package:neostation/widgets/game_box/support_silhouette.dart';

/// Neutral surfaces of the 3D box: what is drawn when a scan is missing.
///
/// None of them imitates a scan. A missing back is a plain surface with a
/// discreet notice, a missing spine its platform's template (game_box_spine_design.dart), a
/// missing support label leaves a blank, neutral label (docs/game-box-3d.md
/// § 5).
class GameBoxNeutralFace extends StatelessWidget {
  const GameBoxNeutralFace({
    super.key,
    required this.color,
    this.notice,
    this.icon,
  });

  final Color color;
  final String? notice;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final onColor = _onColor(color);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color,
        border: Border.all(color: onColor.withValues(alpha: 0.10), width: 1),
      ),
      child: notice == null
          ? const SizedBox.expand()
          : LayoutBuilder(builder: (context, c) {
              final size = (c.maxWidth * 0.07).clamp(7.0, 15.0);
              return Center(
                child: Padding(
                  padding: EdgeInsets.all(c.maxWidth * 0.08),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (icon != null)
                        Icon(icon, size: size * 2.2, color: onColor.withValues(alpha: 0.35)),
                      SizedBox(height: size * 0.5),
                      Text(
                        notice!,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: size,
                          color: onColor.withValues(alpha: 0.55),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }),
    );
  }
}

/// Inside of the box once open: the tray of a plastic case (hub with its
/// gripping teeth, card slot) or the inside of a cardboard box.
class GameBoxInteriorPainter extends CustomPainter {
  GameBoxInteriorPainter({
    required this.kind,
    required this.color,
    this.hub = true,
    this.teeth = true,
    this.cardSlot = false,
    this.contourKind,
  });

  final GameBoxCaseKind kind;
  final Color color;
  final bool hub;
  final bool teeth;
  final bool cardSlot;
  final SupportContourKind? contourKind;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    if (kind == GameBoxCaseKind.cardboard) {
      // Looking into the box through its top: dark cardboard.
      canvas.drawRect(
        rect,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [_shade(color, 0.42), _shade(color, 0.26)],
          ).createShader(rect),
      );
      return;
    }
    canvas.drawRect(rect, Paint()..color = _shade(color, 0.86));
    final unit = size.shortestSide;
    // Moulded tray border.
    final inset = unit * 0.035;
    final tray = RRect.fromRectAndRadius(rect.deflate(inset), Radius.circular(inset));
    canvas.drawRRect(
      tray,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1, inset * 0.3)
        ..color = _lift(color, 0.10),
    );
    if (contourKind == SupportContourKind.umd) {
      // PSP UMD molded D-cradle with bottom release tab and thumb scoop.
      final cradleW = size.width * 0.72;
      final cradleH = size.height * 0.44;
      final cradle = Rect.fromCenter(
        center: rect.center,
        width: cradleW,
        height: cradleH,
      );
      final archR = cradle.width / 2;
      final archCenterY = cradle.top + math.min(archR, cradle.height * 0.56);
      final dPath = Path()
        ..addArc(
          Rect.fromCircle(center: Offset(cradle.center.dx, archCenterY), radius: archR),
          math.pi,
          math.pi,
        )
        ..lineTo(cradle.right, cradle.bottom - unit * 0.04)
        ..quadraticBezierTo(cradle.right, cradle.bottom, cradle.right - unit * 0.04, cradle.bottom)
        ..lineTo(cradle.left + unit * 0.04, cradle.bottom)
        ..quadraticBezierTo(cradle.left, cradle.bottom, cradle.left, cradle.bottom - unit * 0.04)
        ..close();
      canvas.drawPath(dPath, Paint()..color = _shade(color, 0.68));
      canvas.drawPath(
        dPath,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.8, unit * 0.008)
          ..color = _lift(color, 0.14),
      );
      // Finger release recess at base.
      canvas.drawArc(
        Rect.fromCenter(
          center: Offset(cradle.center.dx, cradle.bottom),
          width: cradleW * 0.34,
          height: unit * 0.10,
        ),
        0,
        math.pi,
        true,
        Paint()..color = _shade(color, 0.56),
      );
      return;
    }
    if (cardSlot) {
      // Cartridge clip in the upper right (DS, 3DS, Switch, Vita cases).
      final is3ds = contourKind == SupportContourKind.n3dsCard;
      final isSlimCard =
          contourKind == SupportContourKind.switchCard || contourKind == SupportContourKind.vitaCard;
      final slotW = size.width * (isSlimCard ? 0.24 : 0.36);
      final slotH = size.height * (isSlimCard ? 0.28 : 0.31);
      final slot = Rect.fromCenter(
        center: Offset(size.width * 0.68, size.height * 0.38),
        width: slotW,
        height: slotH,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(slot, Radius.circular(unit * 0.02)),
        Paint()..color = _shade(color, 0.70),
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(slot, Radius.circular(unit * 0.02)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.7, unit * 0.006)
          ..color = _lift(color, 0.10),
      );
      // Side retaining clips + finger scoop beneath the card.
      final clipPaint = Paint()..color = _lift(color, 0.16);
      canvas.drawRect(
        Rect.fromLTWH(slot.left - unit * 0.012, slot.center.dy - slotH * 0.18, unit * 0.018, slotH * 0.36),
        clipPaint,
      );
      canvas.drawRect(
        Rect.fromLTWH(slot.right - unit * 0.006, slot.center.dy - slotH * 0.18, unit * 0.018, slotH * 0.36),
        clipPaint,
      );
      if (is3ds) {
        // Subtle tab recess matching the 3DS lock tab.
        canvas.drawRect(
          Rect.fromLTWH(slot.right - unit * 0.005, slot.top + slotH * 0.04, unit * 0.028, slotH * 0.16),
          Paint()..color = _shade(color, 0.64),
        );
      }
      // Semi-circular finger scoop at bottom of the holder.
      canvas.drawCircle(
        Offset(slot.center.dx, slot.bottom),
        slotW * 0.18,
        Paint()..color = _shade(color, 0.56),
      );
    }
    if (!hub) return;
    final c = rect.center;
    final wellR = unit * 0.455;
    // Recessed circular disc well with subtle bevel and side thumb cutouts.
    canvas.drawCircle(c, wellR, Paint()..color = _shade(color, 0.76));
    canvas.drawCircle(
      c,
      wellR,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.8, unit * 0.008)
        ..color = _lift(color, 0.10),
    );
    for (final side in const [-1.0, 1.0]) {
      canvas.drawCircle(
        c + Offset(side * wellR * 0.94, 0),
        unit * 0.095,
        Paint()..color = _shade(color, 0.66),
      );
    }
    final r = unit * 0.085;
    canvas.drawCircle(c, r * 2.1, Paint()..color = _shade(color, 0.70));
    canvas.drawCircle(
      c,
      r * 2.1,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.8, unit * 0.004)
        ..color = _lift(color, 0.14),
    );
    canvas.drawCircle(c, r, Paint()..color = _lift(color, 0.08));
    if (teeth) {
      // Flexible gripping teeth of the spindle rosette visible through the
      // disc's transparent evenOdd center hole.
      final paint = Paint()
        ..strokeWidth = math.max(0.9, unit * 0.007)
        ..color = _shade(color, 0.48);
      for (var i = 0; i < 12; i++) {
        final a = i * math.pi / 6;
        canvas.drawLine(
          c + Offset(math.cos(a), math.sin(a)) * (r * 0.30),
          c + Offset(math.cos(a), math.sin(a)) * r * 0.98,
          paint,
        );
      }
      canvas.drawCircle(c, r * 0.30, Paint()..color = _shade(color, 0.40));
    }
  }

  @override
  bool shouldRepaint(GameBoxInteriorPainter old) =>
      old.kind != kind ||
      old.color != color ||
      old.hub != hub ||
      old.teeth != teeth ||
      old.cardSlot != cardSlot ||
      old.contourKind != contourKind;
}

/// Inside of the opening panel: the booklet clips of a keep case, the clear
/// lid of a jewel case, the flap of a cardboard box.
class GameBoxLidInnerPainter extends CustomPainter {
  GameBoxLidInnerPainter({required this.kind, required this.color});
  final GameBoxCaseKind kind;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    switch (kind) {
      case GameBoxCaseKind.cardboard:
        canvas.drawRect(rect, Paint()..color = _shade(color, 0.92));
        return;
      case GameBoxCaseKind.jewelCase:
        canvas.drawRect(rect, Paint()..color = Color.lerp(color, const Color(0xFF9097A0), 0.18)!);
        // The four tabs that hold the booklet.
        final tab = Paint()..color = _lift(color, 0.20);
        final w = size.width * 0.05, h = size.height * 0.035;
        for (final o in [
          Offset(size.width * 0.12, size.height * 0.04),
          Offset(size.width * 0.12, size.height * 0.925),
          Offset(size.width * 0.83, size.height * 0.04),
          Offset(size.width * 0.83, size.height * 0.925),
        ]) {
          canvas.drawRect(o & Size(w, h), tab);
        }
        return;
      default:
        canvas.drawRect(rect, Paint()..color = _shade(color, 0.90));
        // Two clips for the manual.
        final clip = Paint()..color = _lift(color, 0.14);
        final w = size.width * 0.18, h = size.height * 0.02;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(size.width * 0.41, size.height * 0.06, w, h),
            Radius.circular(h / 2),
          ),
          clip,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(size.width * 0.41, size.height * 0.92, w, h),
            Radius.circular(h / 2),
          ),
          clip,
        );
    }
  }

  @override
  bool shouldRepaint(GameBoxLidInnerPainter old) => old.kind != kind || old.color != color;
}

/// Hinge band of a jewel case lid, on the left of the booklet.
class GameBoxJewelHingePainter extends CustomPainter {
  const GameBoxJewelHingePainter();

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = const Color(0x5C000000));
    final line = Paint()
      ..strokeWidth = math.max(0.6, size.width * 0.06)
      ..color = const Color(0x33FFFFFF);
    canvas.drawLine(Offset(size.width * 0.35, 0), Offset(size.width * 0.35, size.height), line);
    canvas.drawLine(Offset(size.width * 0.92, 0), Offset(size.width * 0.92, size.height), line);
  }

  @override
  bool shouldRepaint(GameBoxJewelHingePainter old) => false;
}

/// The two hinge knuckles at the ends of a jewel case's hinge side.
class GameBoxJewelKnucklePainter extends CustomPainter {
  const GameBoxJewelKnucklePainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = const Color(0x8C0E0E10);
    final h = size.height * 0.085;
    final w = size.width * 0.42;
    canvas.drawRect(Rect.fromLTWH(size.width - w, 0, w, h), paint);
    canvas.drawRect(Rect.fromLTWH(size.width - w, size.height - h, w, h), paint);
    final hi = Paint()
      ..strokeWidth = 0.8
      ..color = const Color(0x40FFFFFF);
    canvas.drawLine(Offset(size.width - w, h), Offset(size.width, h), hi);
    canvas.drawLine(Offset(size.width - w, size.height - h), Offset(size.width, size.height - h), hi);
  }

  @override
  bool shouldRepaint(GameBoxJewelKnucklePainter old) => false;
}

/// Edges of plastic cases (grip ridges on the opening side, sleeve seam on
/// top and bottom) and folded cardboard.
class GameBoxEdgePainter extends CustomPainter {
  GameBoxEdgePainter({
    required this.color,
    this.ridged = false,
    this.seam = false,
    this.cardboard = false,
    this.clear = false,
    this.pxPerMm = 1,
  });

  final Color color;
  final bool ridged;
  final bool seam;
  final bool cardboard;

  /// Clear plastic seen edge-on: lighter along both long borders, where
  /// light runs through the plastic.
  final bool clear;
  final double pxPerMm;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = color);
    if (clear) {
      final band = math.max(0.6, math.min(size.width, size.height) * 0.18);
      final horizontal = size.width >= size.height;
      final glow = Paint()..color = _lift(color, 0.35).withValues(alpha: 0.85);
      if (horizontal) {
        canvas.drawRect(Rect.fromLTWH(0, 0, size.width, band), glow);
        canvas.drawRect(Rect.fromLTWH(0, size.height - band, size.width, band), glow);
      } else {
        canvas.drawRect(Rect.fromLTWH(0, 0, band, size.height), glow);
        canvas.drawRect(Rect.fromLTWH(size.width - band, 0, band, size.height), glow);
      }
    }
    final dark = Paint()
      ..strokeWidth = math.max(0.6, pxPerMm * 0.25)
      ..color = _shade(color, 0.72);
    final light = Paint()
      ..strokeWidth = math.max(0.6, pxPerMm * 0.2)
      ..color = _lift(color, 0.12);
    if (cardboard) {
      // Folded edges of the cardboard.
      canvas.drawLine(rect.topLeft, rect.topRight, light);
      canvas.drawLine(rect.bottomLeft, rect.bottomRight, dark);
      return;
    }
    if (ridged) {
      // Vertical grip ridges along the middle of the opening side.
      final step = math.max(2.0, pxPerMm * 1.4);
      final top = size.height * 0.3, bottom = size.height * 0.7;
      for (var y = top; y < bottom; y += step) {
        canvas.drawLine(Offset(size.width * 0.2, y), Offset(size.width * 0.8, y), dark);
      }
    }
    if (seam) {
      // Where the clear sleeve meets the case.
      canvas.drawLine(
        Offset(size.width * 0.5, 0),
        Offset(size.width * 0.5, size.height),
        dark,
      );
    }
    canvas.drawLine(rect.topLeft, rect.bottomLeft, light);
  }

  @override
  bool shouldRepaint(GameBoxEdgePainter old) =>
      old.color != color || old.ridged != ridged || old.seam != seam ||
      old.cardboard != cardboard || old.clear != clear || old.pxPerMm != pxPerMm;
}

/// A cover that is not a scan of this case: catalogue art (an XMB or
/// console icon, a logo, a 3D render) shown whole and small on a plain
/// sheet, with the known title in plain type (docs/game-box-3d.md § 13). It
/// keeps the art recognisable in the library without presenting it as the
/// print of the box.
class GameBoxNeutralCover extends StatelessWidget {
  const GameBoxNeutralCover({
    super.key,
    required this.art,
    required this.title,
    required this.color,
    this.artAspect,
    this.compact = false,
  });

  final Widget art;
  final String title;
  final Color color;

  /// Width / height of the art (null: square).
  final double? artAspect;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final onColor = _onColor(color);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color,
        border: Border.all(color: onColor.withValues(alpha: 0.10), width: 1),
      ),
      child: LayoutBuilder(builder: (context, c) {
        final w = c.maxWidth, h = c.maxHeight;
        final aspect = (artAspect ?? 1).clamp(0.3, 3.0).toDouble();
        var artW = w * 0.72;
        var artH = artW / aspect;
        if (artH > h * 0.46) {
          artH = h * 0.46;
          artW = artH * aspect;
        }
        final size = (w * 0.075).clamp(6.0, 16.0).toDouble();
        return Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(width: artW, height: artH, child: art),
            if (!compact) ...[
              SizedBox(height: size),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: w * 0.08),
                child: Text(
                  title,
                  maxLines: 3,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: size,
                    color: onColor.withValues(alpha: 0.82),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ],
        );
      }),
    );
  }
}

/// A disc, with its original art when one is known.
///
/// The art (a `support-2D` scan, round with a transparent outside) is clipped
/// to the disc; without art the disc is plain silver with a blank label, never
/// presented as the original print.
class GameBoxDiscFace extends StatelessWidget {
  const GameBoxDiscFace({super.key, required this.style, this.art});

  final GameBoxDiscStyle style;
  final ImageProvider? art;

  @override
  Widget build(BuildContext context) {
    final holeFraction = style.hole / style.diameter;
    Widget disc = CustomPaint(
      painter: _DiscPainter(holeFraction: holeFraction, plain: art == null),
      child: art == null
          ? null
          : ClipPath(
              clipper: _RingClipper(holeFraction),
              child: Image(
                image: art!,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                filterQuality: FilterQuality.medium,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
    );
    if (style.shell) {
      disc = CustomPaint(
        painter: const _UmdShellPainter(),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(4, 5, 4, 9),
          child: disc,
        ),
      );
    }
    return disc;
  }
}

class _RingClipper extends CustomClipper<Path> {
  _RingClipper(this.hole);
  final double hole;

  @override
  Path getClip(Size size) {
    final c = size.center(Offset.zero);
    final r = size.shortestSide / 2;
    return Path()
      ..fillType = PathFillType.evenOdd
      ..addOval(Rect.fromCircle(center: c, radius: r))
      ..addOval(Rect.fromCircle(center: c, radius: r * hole));
  }

  @override
  bool shouldReclip(_RingClipper old) => old.hole != hole;
}

class _DiscPainter extends CustomPainter {
  _DiscPainter({required this.holeFraction, required this.plain});
  final double holeFraction;
  final bool plain;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.shortestSide / 2;
    final rect = Rect.fromCircle(center: c, radius: r);
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..shader = const SweepGradient(
          colors: [
            Color(0xFFCFD3D8), Color(0xFFF2F4F6), Color(0xFFB9BEC6),
            Color(0xFFE6E9ED), Color(0xFFC3C8CF), Color(0xFFCFD3D8),
          ],
        ).createShader(rect),
    );
    if (plain) {
      // Blank label: neutral, so that it cannot pass for the original print.
      canvas.drawCircle(c, r * 0.94, Paint()..color = const Color(0xFFE9EAEC));
      canvas.drawCircle(
        c,
        r * 0.94,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.6, r * 0.01)
          ..color = const Color(0xFFB3B8BF),
      );
    }
    // Clamping ring and hole.
    canvas.drawCircle(c, r * holeFraction * 2.2, Paint()..color = const Color(0x33FFFFFF));
    canvas.drawCircle(c, r * holeFraction, Paint()..color = const Color(0xFF2A2A2E));
  }

  @override
  bool shouldRepaint(_DiscPainter old) =>
      old.holeFraction != holeFraction || old.plain != plain;
}

class _UmdShellPainter extends CustomPainter {
  const _UmdShellPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final path = Path()
      ..moveTo(rect.left, rect.top + size.height * 0.12)
      ..quadraticBezierTo(rect.left, rect.top, rect.left + size.width * 0.12, rect.top)
      ..lineTo(rect.right - size.width * 0.12, rect.top)
      ..quadraticBezierTo(rect.right, rect.top, rect.right, rect.top + size.height * 0.12)
      ..lineTo(rect.right, rect.bottom - size.height * 0.08)
      ..quadraticBezierTo(rect.right, rect.bottom, rect.right - size.width * 0.08, rect.bottom)
      ..lineTo(rect.left + size.width * 0.08, rect.bottom)
      ..quadraticBezierTo(rect.left, rect.bottom, rect.left, rect.bottom - size.height * 0.08)
      ..close();
    canvas.drawPath(path, Paint()..color = const Color(0xCC1E1E22));
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = const Color(0x66FFFFFF),
    );
  }

  @override
  bool shouldRepaint(_UmdShellPainter old) => false;
}

/// Wraps a support's front surface (including [PhysicalMediaWidget] without
/// placing any [CustomPaint] inside it) in its authentic molded shell
/// substrate, non-destructive transparent-padding crop, and subtle hardware
/// finish (optical clamping ring, frosted PSP UMD D-shell rim, cartridge
/// micro-bevel and angle-reactive gloss).
class GameBoxSupportFrontFrame extends StatelessWidget {
  const GameBoxSupportFrontFrame({
    super.key,
    required this.silhouette,
    required this.bodyColor,
    required this.accentColor,
    this.dataSurfaceColor,
    this.mediumKind,
    required this.hasArt,
    this.contentCrop,
    required this.pxPerMm,
    required this.facing,
    required this.child,
  });

  final SupportSilhouette silhouette;
  final Color bodyColor;
  final Color accentColor;
  final Color? dataSurfaceColor;
  final PhysicalMediumKind? mediumKind;
  final bool hasArt;
  final Rect? contentCrop;
  final double pxPerMm;
  final double facing;
  final Widget child;

  bool get _hasMeaningfulCrop {
    final c = contentCrop;
    if (!hasArt || c == null) return false;
    if (c.width <= 0.2 || c.height <= 0.2) return false;
    return (1.0 - c.width) >= 0.02 || (1.0 - c.height) >= 0.02;
  }

  @override
  Widget build(BuildContext context) {
    Widget artwork = child;
    if (_hasMeaningfulCrop) {
      final crop = contentCrop!;
      artwork = LayoutBuilder(builder: (context, constraints) {
        final w = constraints.maxWidth;
        final h = constraints.maxHeight;
        if (!w.isFinite || !h.isFinite || w <= 0 || h <= 0) return child;
        final fullW = w / crop.width;
        final fullH = h / crop.height;
        if (!fullW.isFinite || !fullH.isFinite) return child;
        return ClipRect(
          child: OverflowBox(
            alignment: Alignment.topLeft,
            minWidth: fullW,
            maxWidth: fullW,
            minHeight: fullH,
            maxHeight: fullH,
            child: Transform.translate(
              offset: Offset(-crop.left * fullW, -crop.top * fullH),
              child: SizedBox(width: fullW, height: fullH, child: child),
            ),
          ),
        );
      });
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        IgnorePointer(
          child: CustomPaint(
            painter: _SupportFrontSubstratePainter(
              silhouette: silhouette,
              bodyColor: bodyColor,
              dataSurfaceColor: dataSurfaceColor,
              hasArt: hasArt,
            ),
          ),
        ),
        artwork,
        IgnorePointer(
          child: CustomPaint(
            painter: _SupportFrontHardwareOverlayPainter(
              silhouette: silhouette,
              bodyColor: bodyColor,
              accentColor: accentColor,
              hasArt: hasArt,
              pxPerMm: pxPerMm,
              facing: facing,
            ),
          ),
        ),
      ],
    );
  }
}

class _SupportFrontSubstratePainter extends CustomPainter {
  const _SupportFrontSubstratePainter({
    required this.silhouette,
    required this.bodyColor,
    this.dataSurfaceColor,
    required this.hasArt,
  });

  final SupportSilhouette silhouette;
  final Color bodyColor;
  final Color? dataSurfaceColor;
  final bool hasArt;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    if (silhouette.isOpticalDisc) {
      final base = dataSurfaceColor ?? const Color(0xFFD2D8E2);
      final c = size.center(Offset.zero);
      final r = size.shortestSide / 2;
      final path = silhouette.buildClipPath(size, includeCenterHole: true);
      canvas.save();
      canvas.clipPath(path);
      canvas.drawCircle(
        c,
        r,
        Paint()
          ..shader = RadialGradient(
            colors: [_lift(base, 0.25), base, _shade(base, 0.85)],
            stops: const [0.15, 0.72, 1.0],
          ).createShader(rect),
      );
      canvas.restore();
      return;
    }

    final path = silhouette.buildClipPath(size, mirroredX: false);
    if (silhouette.isUmd) {
      // Translucent frosted polycarbonate D-shell base.
      canvas.drawPath(
        path,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: const [Color(0xFFEAF0F7), Color(0xFFD8E0EC), Color(0xFFCAD4E2)],
          ).createShader(rect),
      );
      // Inner recessed dark disc well.
      final wellC = Offset(size.width / 2, size.height * (silhouette.widthMm / 2 / silhouette.heightMm));
      final wellR = size.width * 0.45;
      canvas.drawCircle(wellC, wellR, Paint()..color = const Color(0xFFCBD2DC));
      return;
    }

    // Authentic molded plastic shell substrate matching the exact silhouette.
    final isLight = bodyColor.computeLuminance() > 0.45;
    canvas.drawPath(
      path,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            _lift(bodyColor, isLight ? 0.08 : 0.10),
            bodyColor,
            _shade(bodyColor, isLight ? 0.90 : 0.82),
          ],
          stops: const [0.0, 0.55, 1.0],
        ).createShader(rect),
    );
    if (!hasArt) {
      // Subtle molded plastic texture lines when no cover scan is loaded.
      final grain = Paint()
        ..color = (isLight ? const Color(0x0A000000) : const Color(0x0BFFFFFF))
        ..strokeWidth = 0.6;
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0
          ..color = _shade(bodyColor, 0.72),
      );
      if (silhouette.contourKind == SupportContourKind.n3dsCard ||
          silhouette.contourKind == SupportContourKind.dsCard) {
        // Subtle recessed label well.
        final well = Rect.fromLTRB(
          size.width * 0.09,
          size.height * 0.16,
          size.width * (silhouette.contourKind == SupportContourKind.n3dsCard ? 0.85 : 0.91),
          size.height * 0.86,
        );
        canvas.drawRRect(RRect.fromRectAndRadius(well, Radius.circular(size.width * 0.02)), grain);
      }
    }
  }

  @override
  bool shouldRepaint(_SupportFrontSubstratePainter old) =>
      old.silhouette.contourKind != silhouette.contourKind ||
      old.silhouette.widthMm != silhouette.widthMm ||
      old.silhouette.heightMm != silhouette.heightMm ||
      old.bodyColor != bodyColor ||
      old.dataSurfaceColor != dataSurfaceColor ||
      old.hasArt != hasArt;
}

class _SupportFrontHardwareOverlayPainter extends CustomPainter {
  const _SupportFrontHardwareOverlayPainter({
    required this.silhouette,
    required this.bodyColor,
    required this.accentColor,
    required this.hasArt,
    required this.pxPerMm,
    required this.facing,
  });

  final SupportSilhouette silhouette;
  final Color bodyColor;
  final Color accentColor;
  final bool hasArt;
  final double pxPerMm;
  final double facing;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final oblique = (1.0 - facing).clamp(0.0, 1.0).toDouble();

    if (silhouette.isOpticalDisc) {
      final c = size.center(Offset.zero);
      final r = size.shortestSide / 2;
      final holeR = r * silhouette.holeFraction;
      // Translucent polycarbonate clamping ring & stacking ridge.
      canvas.drawCircle(
        c,
        holeR * 2.15,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.0, r * 0.08)
          ..color = const Color(0x38FFFFFF),
      );
      canvas.drawCircle(
        c,
        holeR * 1.18,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.7, r * 0.015)
          ..color = const Color(0x88FFFFFF),
      );
      // Outer clear bevel edge.
      canvas.drawCircle(
        c,
        r - math.max(0.6, r * 0.008),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.8, r * 0.018)
          ..color = const Color(0x70FFFFFF),
      );
      if (oblique > 0.015) {
        canvas.save();
        canvas.clipPath(silhouette.buildClipPath(size, includeCenterHole: true));
        canvas.drawRect(
          rect,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Colors.white.withValues(alpha: 0.16 * oblique),
                Colors.white.withValues(alpha: 0.0),
                Colors.white.withValues(alpha: 0.09 * oblique),
              ],
              stops: const [0.0, 0.48, 1.0],
            ).createShader(rect),
        );
        canvas.restore();
      }
      return;
    }

    final path = silhouette.buildClipPath(size, mirroredX: false);
    if (silhouette.isUmd) {
      // Frosted translucent polycarbonate rim framing the circular disc window.
      final wellC = Offset(size.width / 2, size.height * (silhouette.widthMm / 2 / silhouette.heightMm));
      final winR = size.width * 0.43;
      final framePath = Path()
        ..fillType = PathFillType.evenOdd
        ..addPath(path, Offset.zero)
        ..addOval(Rect.fromCircle(center: wellC, radius: winR));
      canvas.drawPath(
        framePath,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              const Color(0xB8F1F5FA),
              const Color(0x9CDCE4EE),
              const Color(0xB8CBD5E1),
            ],
          ).createShader(rect),
      );
      // Clear inner window bevel.
      canvas.drawCircle(
        wellC,
        winR,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.9, pxPerMm * 0.35)
          ..color = const Color(0xAAFFFFFF),
      );
      // Subtle molded bottom insertion triangle ▲.
      final arrowY = size.height * 0.94;
      final arrowS = size.width * 0.032;
      final tri = Path()
        ..moveTo(size.width / 2, arrowY - arrowS)
        ..lineTo(size.width / 2 + arrowS * 0.9, arrowY + arrowS * 0.5)
        ..lineTo(size.width / 2 - arrowS * 0.9, arrowY + arrowS * 0.5)
        ..close();
      canvas.drawPath(tri, Paint()..color = const Color(0x55718096));
      // Outer ultrasonic weld rim highlight.
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.9, pxPerMm * 0.4)
          ..color = const Color(0xCCFFFFFF),
      );
      return;
    }

    // Crisp perimeter micro-bevel for cartridges & game cards.
    final strokeW = (pxPerMm * 0.32).clamp(0.7, 2.0).toDouble();
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW
        ..color = Colors.black.withValues(alpha: 0.22),
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW * 0.65
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Colors.white.withValues(alpha: hasArt ? 0.22 : 0.30),
            Colors.white.withValues(alpha: 0.04),
            Colors.black.withValues(alpha: 0.16),
          ],
          stops: const [0.0, 0.5, 1.0],
        ).createShader(rect),
    );

    if (oblique > 0.015) {
      // Subtle angled plastic sheen (zero when facing straight on).
      canvas.save();
      canvas.clipPath(path);
      canvas.drawRect(
        rect,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Colors.white.withValues(alpha: 0.13 * oblique),
              Colors.white.withValues(alpha: 0.0),
              Colors.white.withValues(alpha: 0.05 * oblique),
            ],
            stops: const [0.0, 0.45, 1.0],
          ).createShader(rect),
      );
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_SupportFrontHardwareOverlayPainter old) =>
      old.silhouette.contourKind != silhouette.contourKind ||
      old.bodyColor != bodyColor ||
      old.accentColor != accentColor ||
      old.hasArt != hasArt ||
      (old.pxPerMm - pxPerMm).abs() > 0.2 ||
      (old.facing - facing).abs() > 0.015;
}

/// Realistic molded side-wall painter for extruded supports: parting seam
/// between shell halves, cylindrical bevel shading, optical polycarbonate
/// refraction, frosted PSP UMD walls, and recessed bottom PCB connector edge
/// with gold fingers on exposed-contact cartridges/HuCards.
class GameBoxSupportEdgePainter extends CustomPainter {
  const GameBoxSupportEdgePainter({
    required this.role,
    required this.contourKind,
    required this.bodyColor,
    this.dataSurfaceColor,
    this.pxPerMm = 1.0,
  });

  final SupportEdgeRole role;
  final SupportContourKind contourKind;
  final Color bodyColor;
  final Color? dataSurfaceColor;
  final double pxPerMm;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;

    // Inner spindle hole wall of an optical disc: clear sparkling polycarbonate.
    if (role == SupportEdgeRole.innerHole) {
      canvas.drawRect(
        rect,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xD8E8EEF6), Color(0x99C7D1DF), Color(0xD8E8EEF6)],
            stops: [0.0, 0.5, 1.0],
          ).createShader(rect),
      );
      return;
    }

    // Outer optical disc rim: translucent light-piped polycarbonate + data tint.
    if (contourKind == SupportContourKind.opticalDisc) {
      final tint = dataSurfaceColor ?? bodyColor;
      final isDark = tint.computeLuminance() < 0.12;
      canvas.drawRect(
        rect,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              isDark ? _lift(tint, 0.30) : const Color(0xFFEFF3F8),
              isDark ? tint : Color.lerp(tint, const Color(0xFFE2E8F0), 0.35)!,
              isDark ? _lift(tint, 0.22) : const Color(0xFFEFF3F8),
            ],
            stops: const [0.0, 0.5, 1.0],
          ).createShader(rect),
      );
      return;
    }

    // PSP UMD frosted translucent polycarbonate shell wall with weld line.
    if (contourKind == SupportContourKind.umd) {
      canvas.drawRect(
        rect,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color(0xFFF6F9FC),
              Color(0xFFD5DFEC),
              Color(0xFFB7C4D6),
              Color(0xFFD5DFEC),
              Color(0xFFF2F6FA),
            ],
            stops: [0.0, 0.22, 0.5, 0.78, 1.0],
          ).createShader(rect),
      );
      // Ultrasonic seam line.
      final seamY = size.height * 0.5;
      canvas.drawLine(
        Offset(0, seamY),
        Offset(size.width, seamY),
        Paint()
          ..color = const Color(0x55718096)
          ..strokeWidth = math.max(0.5, pxPerMm * 0.18),
      );
      return;
    }

    // Cartridges, cards, HuCards, floppies, cassettes: cylindrical bevel shading.
    final isLight = bodyColor.computeLuminance() > 0.45;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            _lift(bodyColor, isLight ? 0.16 : 0.22),
            bodyColor,
            _shade(bodyColor, isLight ? 0.88 : 0.78),
            bodyColor,
            _lift(bodyColor, isLight ? 0.12 : 0.18),
          ],
          stops: const [0.0, 0.18, 0.50, 0.82, 1.0],
        ).createShader(rect),
    );

    // Molded parting seam between front and back shell halves.
    final seamPaint = Paint()
      ..color = Colors.black.withValues(alpha: isLight ? 0.24 : 0.42)
      ..strokeWidth = math.max(0.5, pxPerMm * 0.16);
    canvas.drawLine(
      Offset(0, size.height * 0.5),
      Offset(size.width, size.height * 0.5),
      seamPaint,
    );
    canvas.drawLine(
      Offset(0, size.height * 0.5 + seamPaint.strokeWidth),
      Offset(size.width, size.height * 0.5 + seamPaint.strokeWidth),
      Paint()
        ..color = Colors.white.withValues(alpha: isLight ? 0.25 : 0.12)
        ..strokeWidth = math.max(0.4, seamPaint.strokeWidth * 0.6),
    );

    // Bottom PCB connector slot / gold edge contacts.
    if (role == SupportEdgeRole.bottomConnector && size.width > 4) {
      final slot = Rect.fromLTRB(
        size.width * 0.08,
        size.height * 0.22,
        size.width * 0.92,
        size.height * 0.78,
      );
      canvas.drawRect(slot, Paint()..color = const Color(0xFF141518));
      final exposedPins = contourKind == SupportContourKind.gbCart ||
          contourKind == SupportContourKind.gbcCart ||
          contourKind == SupportContourKind.gbaCart ||
          contourKind == SupportContourKind.huCard;
      if (exposedPins) {
        final count = contourKind == SupportContourKind.huCard ? 16 : 12;
        final step = slot.width / count;
        final gold = Paint()..color = const Color(0xFFD8B24E);
        for (var i = 0; i < count; i++) {
          canvas.drawRect(
            Rect.fromLTWH(slot.left + i * step + step * 0.2, slot.top + slot.height * 0.22, step * 0.6, slot.height * 0.56),
            gold,
          );
        }
      } else {
        // Dark green/brown recessed PCB strip inside home console / card bay.
        canvas.drawRect(
          Rect.fromLTRB(
            slot.left + slot.width * 0.04,
            slot.top + slot.height * 0.36,
            slot.right - slot.width * 0.04,
            slot.top + slot.height * 0.64,
          ),
          Paint()..color = const Color(0xFF1E3A2B),
        );
      }
      return;
    }

    // Subtle molded grip ribs on top/side walls of cartridges.
    final hasRidges = (role == SupportEdgeRole.top || role == SupportEdgeRole.left || role == SupportEdgeRole.right) &&
        (contourKind == SupportContourKind.gbCart ||
            contourKind == SupportContourKind.gbcCart ||
            contourKind == SupportContourKind.gbaCart ||
            contourKind == SupportContourKind.archedCart ||
            contourKind == SupportContourKind.nesCart) &&
        size.width > 12;
    if (hasRidges) {
      final step = math.max(2.6, pxPerMm * 2.2);
      final ridgeDark = Paint()
        ..color = Colors.black.withValues(alpha: 0.14)
        ..strokeWidth = math.max(0.5, pxPerMm * 0.2);
      for (var x = size.width * 0.20; x < size.width * 0.80; x += step) {
        canvas.drawLine(Offset(x, size.height * 0.12), Offset(x, size.height * 0.88), ridgeDark);
      }
    }
  }

  @override
  bool shouldRepaint(GameBoxSupportEdgePainter old) =>
      old.role != role ||
      old.contourKind != contourKind ||
      old.bodyColor != bodyColor ||
      old.dataSurfaceColor != dataSurfaceColor ||
      (old.pxPerMm - pxPerMm).abs() > 0.2;
}

/// The data side of a disc (docs/game-box-3d.md § 30 & § 31), drawn: no scan
/// of it is ever fetched. Optical discs show a true transparent `evenOdd`
/// center spindle hole, BCA matrix micro-ring, translucent clamping hub,
/// stacking ridge, and 2-lobe anisotropic rainbow diffraction responsive to
/// yaw + pitch. PSP UMD renders a frosted translucent polycarbonate D-shell
/// with brushed steel center magnetic hub and an oval/keyhole laser read
/// window exposing the iridescent 60 mm disc only inside the aperture.
class GameBoxDiscDataFace extends StatelessWidget {
  const GameBoxDiscDataFace({
    super.key,
    required this.style,
    this.black = false,
    this.sheenAngle = 0,
    this.dataSurfaceColor,
    this.dualRingGdRom = false,
    this.silhouette,
  });

  final GameBoxDiscStyle style;
  final bool black;
  final double sheenAngle;
  final Color? dataSurfaceColor;
  final bool dualRingGdRom;
  final SupportSilhouette? silhouette;

  @override
  Widget build(BuildContext context) {
    if (style.shell) {
      return CustomPaint(
        painter: _UmdBackPainter(
          sheenAngle: sheenAngle,
          silhouette: silhouette,
        ),
        child: const SizedBox.expand(),
      );
    }
    return CustomPaint(
      painter: _DiscDataPainter(
        holeFraction: style.hole / style.diameter,
        black: black,
        sheenAngle: sheenAngle,
        dataSurfaceColor: dataSurfaceColor,
        dualRingGdRom: dualRingGdRom,
      ),
      child: const SizedBox.expand(),
    );
  }
}

/// Authentic Sony PSP UMD back: frosted translucent polycarbonate D-shaped
/// caddy, brushed steel magnetic center spindle hub, structural ribs, and
/// oval rear laser read window revealing the iridescent 60 mm optical disc.
class _UmdBackPainter extends CustomPainter {
  const _UmdBackPainter({required this.sheenAngle, this.silhouette});

  final double sheenAngle;
  final SupportSilhouette? silhouette;

  static const _rainbowBands = [
    Color(0x00FFFFFF),
    Color(0x66FF5E7A),
    Color(0x66FFC94D),
    Color(0x6643D6A8),
    Color(0x663FA2FF),
    Color(0x66A66BFF),
    Color(0x00FFFFFF),
    Color(0x00FFFFFF),
    Color(0x66FF5E7A),
    Color(0x66FFC94D),
    Color(0x6643D6A8),
    Color(0x663FA2FF),
    Color(0x66A66BFF),
    Color(0x00FFFFFF),
  ];

  Path _dPath(Size size) {
    if (silhouette != null) return silhouette!.buildClipPath(size, mirroredX: true);
    final w = size.width, h = size.height;
    final r = w / 2;
    return Path()
      ..addArc(Rect.fromCircle(center: Offset(r, r), radius: r), math.pi, math.pi)
      ..lineTo(w, h - w * 0.08)
      ..quadraticBezierTo(w, h, w - w * 0.08, h)
      ..lineTo(w * 0.08, h)
      ..quadraticBezierTo(0, h, 0, h - w * 0.08)
      ..close();
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final shellPath = _dPath(size);
    final w = size.width, h = size.height;
    final hubCenter = Offset(w * 0.5, w * 0.5);
    final discR = w * 0.455;

    // 1. Frosted translucent polycarbonate shell base.
    canvas.save();
    canvas.clipPath(shellPath);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFF3F7FC), Color(0xFFDCE4EF), Color(0xFFC5D0DF)],
        ).createShader(rect),
    );

    // Subtle internal circular disc silhouette visible through frosted plastic.
    canvas.drawCircle(
      hubCenter,
      discR,
      Paint()
        ..color = const Color(0x2894A3B8),
    );
    canvas.drawCircle(
      hubCenter,
      discR,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.0, w * 0.012)
        ..color = const Color(0x50FFFFFF),
    );

    // Molded internal structural ribs near bottom.
    final ribPaint = Paint()
      ..color = const Color(0x33718096)
      ..strokeWidth = math.max(0.7, w * 0.008);
    canvas.drawLine(Offset(w * 0.14, h * 0.89), Offset(w * 0.86, h * 0.89), ribPaint);
    canvas.drawLine(Offset(w * 0.22, h * 0.93), Offset(w * 0.78, h * 0.93), ribPaint);

    // 2. Signature oval/keyhole rear laser read aperture window exposing the
    //    iridescent 60 mm silver optical disc strictly inside the opening.
    final apertureRect = Rect.fromLTWH(w * 0.54, h * 0.30, w * 0.37, h * 0.38);
    final aperturePath = Path()
      ..addRRect(RRect.fromRectAndRadius(apertureRect, Radius.circular(w * 0.13)));
    // Dark recessed aperture frame shadow.
    canvas.drawPath(
      aperturePath,
      Paint()..color = const Color(0xFF1E222A),
    );
    canvas.save();
    canvas.clipPath(aperturePath);
    final discRect = Rect.fromCircle(center: hubCenter, radius: discR);
    canvas.drawCircle(
      hubCenter,
      discR,
      Paint()
        ..shader = const RadialGradient(
          colors: [Color(0xFFEEF2F7), Color(0xFFC4CBD6), Color(0xFF9EA8B7)],
          stops: [0.3, 0.7, 1.0],
        ).createShader(discRect),
    );
    canvas.drawCircle(
      hubCenter,
      discR,
      Paint()
        ..shader = SweepGradient(
          colors: _rainbowBands,
          transform: GradientRotation(sheenAngle),
        ).createShader(discRect),
    );
    // Fine concentric track glint inside aperture.
    for (final f in const [0.45, 0.62, 0.78, 0.90]) {
      canvas.drawCircle(
        hubCenter,
        discR * f,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.4, w * 0.004)
          ..color = const Color(0x28FFFFFF),
      );
    }
    canvas.restore();
    // Crisp molded bevel around laser window.
    canvas.drawPath(
      aperturePath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.0, w * 0.014)
        ..color = const Color(0xFFEFF4FA),
    );
    canvas.drawPath(
      aperturePath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.6, w * 0.007)
        ..color = const Color(0x7064748B),
    );

    // 3. Central brushed steel magnetic spindle hub.
    final hubR = w * 0.145;
    final hubRect = Rect.fromCircle(center: hubCenter, radius: hubR);
    // Recessed hub well.
    canvas.drawCircle(hubCenter, hubR * 1.18, Paint()..color = const Color(0x66718096));
    // Brushed steel plate.
    canvas.drawCircle(
      hubCenter,
      hubR,
      Paint()
        ..shader = SweepGradient(
          colors: const [
            Color(0xFFBFC6D0),
            Color(0xFFF2F5F9),
            Color(0xFF9EA6B2),
            Color(0xFFE5EAF0),
            Color(0xFFB0B8C4),
            Color(0xFFBFC6D0),
          ],
          transform: GradientRotation(sheenAngle * 0.4),
        ).createShader(hubRect),
    );
    // Lathe rings.
    for (final f in const [0.42, 0.65, 0.85]) {
      canvas.drawCircle(
        hubCenter,
        hubR * f,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.4, w * 0.004)
          ..color = const Color(0x40475569),
      );
    }
    // Center spindle dimple and dual drive pin holes.
    canvas.drawCircle(hubCenter, hubR * 0.18, Paint()..color = const Color(0xFF475569));
    canvas.drawCircle(hubCenter + Offset(hubR * 0.48, 0), hubR * 0.09, Paint()..color = const Color(0xFF475569));
    canvas.drawCircle(hubCenter - Offset(hubR * 0.48, 0), hubR * 0.09, Paint()..color = const Color(0xFF475569));

    // Directional lock arrow near bottom left.
    final arrowP = Path()
      ..moveTo(w * 0.24, h * 0.78)
      ..lineTo(w * 0.20, h * 0.83)
      ..lineTo(w * 0.28, h * 0.83)
      ..close();
    canvas.drawPath(arrowP, Paint()..color = const Color(0x5564748B));
    canvas.restore();

    // Outer polycarbonate weld rim highlight.
    canvas.drawPath(
      shellPath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.0, w * 0.015)
        ..color = const Color(0xCCFFFFFF),
    );
    canvas.drawPath(
      shellPath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.6, w * 0.007)
        ..color = const Color(0x5564748B),
    );
  }

  @override
  bool shouldRepaint(_UmdBackPainter old) =>
      (old.sheenAngle - sheenAngle).abs() > 0.01 ||
      old.silhouette?.widthMm != silhouette?.widthMm;
}

class _DiscDataPainter extends CustomPainter {
  _DiscDataPainter({
    required this.holeFraction,
    required this.black,
    required this.sheenAngle,
    this.dataSurfaceColor,
    this.dualRingGdRom = false,
  });

  final double holeFraction;
  final bool black;
  final double sheenAngle;
  final Color? dataSurfaceColor;
  final bool dualRingGdRom;

  static const _bands = [
    Color(0x00FFFFFF), Color(0x66FF5E7A), Color(0x66FFC94D), Color(0x6643D6A8), Color(0x663FA2FF), Color(0x66A66BFF),
    Color(0x00FFFFFF), Color(0x00FFFFFF), Color(0x66FF5E7A), Color(0x66FFC94D), Color(0x6643D6A8), Color(0x663FA2FF),
    Color(0x66A66BFF), Color(0x00FFFFFF),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.shortestSide / 2;
    if (r <= 0) return;
    final rect = Rect.fromCircle(center: c, radius: r);
    final surface = dataSurfaceColor;
    final darkSurface = black || (surface != null && surface.computeLuminance() < 0.08);
    final List<Color> gradientColors;
    if (surface != null) {
      gradientColors = [
        Color.lerp(surface, Colors.white, darkSurface ? 0.16 : 0.24)!,
        surface,
        Color.lerp(surface, Colors.black, darkSurface ? 0.34 : 0.20)!,
      ];
    } else if (black) {
      gradientColors = const [Color(0xFF2D2B3A), Color(0xFF17161E), Color(0xFF0D0D12)];
    } else {
      gradientColors = const [Color(0xFFEAF0F6), Color(0xFFC5CCD6), Color(0xFFAEB6C2)];
    }
    canvas.save();
    // True transparent evenOdd center spindle hole.
    canvas.clipPath(Path()
      ..fillType = PathFillType.evenOdd
      ..addOval(rect)
      ..addOval(Rect.fromCircle(center: c, radius: r * holeFraction)));
    // Recording area, lighter toward its mirror band.
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..shader = RadialGradient(
          colors: gradientColors,
          stops: const [0.33, 0.72, 1.0],
        ).createShader(rect),
    );
    // Anisotropic dual-lobe holographic rainbow diffraction.
    final rainbow = Paint()
      ..shader = SweepGradient(colors: _bands, transform: GradientRotation(sheenAngle)).createShader(rect);
    if (darkSurface) rainbow.color = const Color(0xAA000000);
    canvas.drawCircle(c, r * 0.985, rainbow);
    // Subtle secondary counter-rotating sheen lobe.
    canvas.drawCircle(
      c,
      r * 0.96,
      Paint()
        ..shader = SweepGradient(
          colors: const [
            Color(0x00FFFFFF),
            Color(0x28FFFFFF),
            Color(0x00FFFFFF),
            Color(0x00FFFFFF),
            Color(0x20FFFFFF),
            Color(0x00FFFFFF),
          ],
          transform: GradientRotation(-sheenAngle * 0.65 + 0.8),
        ).createShader(rect),
    );
    if (dualRingGdRom) {
      // Signature Sega Dreamcast GD-ROM dual-density separation ring.
      canvas.drawCircle(
        c,
        r * 0.52,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.0, r * 0.025)
          ..color = const Color(0x66FFFFFF),
      );
      canvas.drawCircle(
        c,
        r * 0.50,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.6, r * 0.012)
          ..color = const Color(0x40000000),
      );
    }
    // Outer lead-out rim & clear polycarbonate bevel.
    canvas.drawCircle(
      c,
      r * 0.990,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.7, r * 0.018)
        ..color = darkSurface
            ? const Color(0xFF474654)
            : (surface != null ? Color.lerp(surface, Colors.white, 0.35)! : const Color(0xFFE0E6EE)),
    );
    // Mirror band.
    canvas.drawCircle(
      c,
      r * 0.39,
      Paint()..color = darkSurface ? const Color(0xFF383744) : const Color(0xFFF3F6FA),
    );
    // BCA (Burst Cutting Area) matrix micro-ticks ring.
    final bcaPaint = Paint()
      ..color = darkSurface ? const Color(0x40FFFFFF) : const Color(0x35334155)
      ..strokeWidth = math.max(0.6, r * 0.012);
    for (var i = 0; i < 42; i++) {
      if (i % 3 == 1) continue;
      final a = i * (2 * math.pi / 42);
      canvas.drawLine(
        c + Offset(math.cos(a), math.sin(a)) * (r * 0.325),
        c + Offset(math.cos(a), math.sin(a)) * (r * 0.375),
        bcaPaint,
      );
    }
    // Translucent clamping ring & raised stacking ridge.
    canvas.drawCircle(c, r * 0.31, Paint()..color = const Color(0xB8DCE2EA));
    canvas.drawCircle(
      c,
      r * 0.28,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.8, r * 0.022)
        ..color = const Color(0x88FFFFFF),
    );
    canvas.drawCircle(
      c,
      r * holeFraction * 1.24,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.6, r * 0.014)
        ..color = const Color(0x99FFFFFF),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DiscDataPainter old) =>
      old.holeFraction != holeFraction ||
      old.black != black ||
      (old.sheenAngle - sheenAngle).abs() > 0.01 ||
      old.dataSurfaceColor != dataSurfaceColor ||
      old.dualRingGdRom != dualRingGdRom;
}

/// The back of a cartridge or card (docs/game-box-3d.md § 30 & § 31), drawn
/// to match its exact [SupportSilhouette] (`mirroredX: true`). Real hardware
/// details: 17 recessed gold contacts between molded plastic divider ribs on
/// DS/3DS, 8 wide gold contacts on Switch/Switch 2, 10 on Vita, 20 on HuCard,
/// authentic Gamebit/Tri-wing screws and bottom PCB connector bay on retro
/// cartridges. Never invents a fake label.
class GameBoxCartridgeBack extends StatelessWidget {
  const GameBoxCartridgeBack({
    super.key,
    required this.style,
    this.bodyColorOverride,
    this.cutCornerOverride,
    this.rightLockTab = false,
    this.topArch = false,
    this.isCardOverride,
    this.isHuCardOverride,
    this.silhouette,
  });

  final GameBoxCartridgeStyle style;
  final Color? bodyColorOverride;
  final bool? cutCornerOverride;
  final bool rightLockTab;
  final bool topArch;
  final bool? isCardOverride;
  final bool? isHuCardOverride;
  final SupportSilhouette? silhouette;

  @override
  Widget build(BuildContext context) => CustomPaint(
        painter: _CartridgeBackPainter(
          style,
          bodyColorOverride: bodyColorOverride,
          cutCornerOverride: cutCornerOverride,
          rightLockTab: rightLockTab,
          topArch: topArch,
          isCardOverride: isCardOverride,
          isHuCardOverride: isHuCardOverride,
          silhouette: silhouette,
        ),
        child: const SizedBox.expand(),
      );
}

class _CartridgeBackPainter extends CustomPainter {
  _CartridgeBackPainter(
    this.style, {
    this.bodyColorOverride,
    this.cutCornerOverride,
    this.rightLockTab = false,
    this.topArch = false,
    this.isCardOverride,
    this.isHuCardOverride,
    this.silhouette,
  });

  final GameBoxCartridgeStyle style;
  final Color? bodyColorOverride;
  final bool? cutCornerOverride;
  final bool rightLockTab;
  final bool topArch;
  final bool? isCardOverride;
  final bool? isHuCardOverride;
  final SupportSilhouette? silhouette;

  static const _cards = {'ds', '3ds', 'switch', 'switch2', 'vita'};
  static const _bareContacts = {'gb', 'gbc', 'gba', 'gg', 'lynx'};

  Path _bodyPath(Size size) {
    if (silhouette != null) {
      return silhouette!.buildClipPath(size, mirroredX: true);
    }
    final rect = Offset.zero & size;
    final cutCorner = cutCornerOverride ?? style.cutCorner;
    final radius = Radius.circular(
      style.width <= 0 ? size.width * 0.04 : size.width * style.cornerRadius / style.width,
    );
    final body = Path();
    if (cutCorner) {
      // Seen from behind, the Game Boy top-right cut corner sits on top-left.
      final cut = size.width * 0.12;
      body
        ..moveTo(rect.left + cut, rect.top)
        ..lineTo(rect.right - radius.x, rect.top)
        ..quadraticBezierTo(rect.right, rect.top, rect.right, rect.top + radius.y)
        ..lineTo(rect.right, rect.bottom - radius.y)
        ..quadraticBezierTo(rect.right, rect.bottom, rect.right - radius.x, rect.bottom)
        ..lineTo(rect.left + radius.x, rect.bottom)
        ..quadraticBezierTo(rect.left, rect.bottom, rect.left, rect.bottom - radius.y)
        ..lineTo(rect.left, rect.top + cut)
        ..close();
    } else if (rightLockTab) {
      final tabW = size.width * 0.062;
      final tabTop = size.height * 0.025;
      final tabBot = size.height * 0.16;
      body
        ..moveTo(tabW, tabTop)
        ..lineTo(size.width - radius.x, 0)
        ..quadraticBezierTo(size.width, 0, size.width, radius.y)
        ..lineTo(size.width, size.height - radius.y)
        ..quadraticBezierTo(size.width, size.height, size.width - radius.x, size.height)
        ..lineTo(tabW + radius.x, size.height)
        ..quadraticBezierTo(tabW, size.height, tabW, size.height - radius.y)
        ..lineTo(tabW, tabBot)
        ..lineTo(0, tabBot)
        ..lineTo(0, tabTop)
        ..close();
    } else if (topArch) {
      final archY = size.height * 0.14;
      body
        ..moveTo(0, archY)
        ..quadraticBezierTo(size.width / 2, -size.height * 0.04, size.width, archY)
        ..lineTo(size.width, size.height - radius.y)
        ..quadraticBezierTo(size.width, size.height, size.width - radius.x, size.height)
        ..lineTo(radius.x, size.height)
        ..quadraticBezierTo(0, size.height, 0, size.height - radius.y)
        ..close();
    } else {
      body.addRRect(RRect.fromRectAndRadius(rect, radius));
    }
    return body;
  }

  void _drawScrew(Canvas canvas, Offset center, double radius, Color bodyColor) {
    // Recessed screw well.
    canvas.drawCircle(center, radius * 1.45, Paint()..color = _shade(bodyColor, 0.72));
    canvas.drawCircle(
      center,
      radius * 1.45,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.5, radius * 0.25)
        ..color = _lift(bodyColor, 0.10),
    );
    // Brushed metal screw head.
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = RadialGradient(
          colors: const [Color(0xFFDDE2EA), Color(0xFF9EA6B2), Color(0xFF69727E)],
          stops: const [0.1, 0.65, 1.0],
        ).createShader(Rect.fromCircle(center: center, radius: radius)),
    );
    // Tri-wing / Gamebit slot detail.
    final slotPaint = Paint()
      ..strokeWidth = math.max(0.6, radius * 0.26)
      ..strokeCap = StrokeCap.round
      ..color = const Color(0xFF2D333B);
    canvas.drawLine(center - Offset(radius * 0.55, 0), center + Offset(radius * 0.55, 0), slotPaint);
    canvas.drawLine(center - Offset(0, radius * 0.55), center + Offset(0, radius * 0.55), slotPaint);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final bodyColor = bodyColorOverride ?? style.bodyColor;
    final isLight = bodyColor.computeLuminance() > 0.45;
    final body = _bodyPath(size);

    // Molded shell gradient.
    canvas.drawPath(
      body,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            _shade(bodyColor, isLight ? 0.96 : 0.98),
            _shade(bodyColor, 0.90),
            _shade(bodyColor, 0.80),
          ],
          stops: const [0.0, 0.55, 1.0],
        ).createShader(rect),
    );
    // Micro-bevel border.
    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.9, size.width * 0.012)
        ..color = _shade(bodyColor, 0.62),
    );
    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.6, size.width * 0.006)
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Colors.white.withValues(alpha: isLight ? 0.42 : 0.18),
            Colors.white.withValues(alpha: 0.02),
            Colors.black.withValues(alpha: 0.24),
          ],
        ).createShader(rect),
    );

    final contour = silhouette?.contourKind;
    final is3ds = contour == SupportContourKind.n3dsCard || rightLockTab || style.id == '3ds';
    final isDs = contour == SupportContourKind.dsCard || style.id == 'ds';
    final isSwitch = contour == SupportContourKind.switchCard || style.id == 'switch' || style.id == 'switch2';
    final isVita = contour == SupportContourKind.vitaCard || style.id == 'vita';
    final card = isCardOverride ?? (is3ds || isDs || isSwitch || isVita || _cards.contains(style.id));
    final hucard = isHuCardOverride ?? (contour == SupportContourKind.huCard || style.id == 'hucard');

    // Gold contact metallic shader.
    final goldShader = const LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [Color(0xFFF3DC85), Color(0xFFD9B24C), Color(0xFFAA8226), Color(0xFFE5C463)],
      stops: [0.0, 0.35, 0.72, 1.0],
    ).createShader(rect);
    final gold = Paint()..shader = goldShader;

    if (card || hucard) {
      // Recessed molded rear panel below/above the contacts.
      final panelLeft = size.width * (is3ds ? 0.16 : 0.11);
      final panelRight = size.width * 0.89;
      final panel = Rect.fromLTRB(
        panelLeft,
        size.height * (hucard ? 0.08 : 0.31),
        panelRight,
        size.height * (hucard ? 0.80 : 0.88),
      );
      final panelR = Radius.circular(size.width * 0.03);
      canvas.drawRRect(RRect.fromRectAndRadius(panel, panelR), Paint()..color = _shade(bodyColor, 0.85));
      canvas.drawRRect(
        RRect.fromRectAndRadius(panel, panelR),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.6, size.width * 0.008)
          ..color = _shade(bodyColor, 0.68),
      );

      // Authentic gold contacts separated by molded plastic divider ribs.
      final count = hucard
          ? 20
          : (is3ds || isDs ? 17 : (isSwitch ? 8 : 10));
      final top = hucard ? size.height * 0.845 : size.height * 0.05;
      final height = size.height * (hucard ? 0.11 : (isSwitch ? 0.21 : 0.19));
      final left = size.width * (is3ds ? 0.175 : 0.115);
      final span = size.width * (is3ds ? 0.71 : 0.77);
      final step = span / count;

      // Dark PCB recess cavity behind pins.
      final bay = Rect.fromLTWH(left - step * 0.18, top - size.height * 0.012, span + step * 0.36, height + size.height * 0.024);
      canvas.drawRRect(
        RRect.fromRectAndRadius(bay, Radius.circular(size.width * 0.012)),
        Paint()..color = const Color(0xFF1A3122),
      );

      final divider = Paint()..color = _shade(bodyColor, 0.82);
      for (var i = 0; i < count; i++) {
        final px = left + i * step;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(px + step * 0.18, top + height * 0.08, step * 0.64, height * 0.84),
            Radius.circular(step * 0.10),
          ),
          gold,
        );
        // Subtle specular tip highlight on each pin.
        canvas.drawRect(
          Rect.fromLTWH(px + step * 0.22, top + height * 0.14, step * 0.56, height * 0.16),
          Paint()..color = const Color(0x55FFFFFF),
        );
        // Molded divider rib separating adjacent pins on DS / 3DS / Switch.
        if (i < count - 1 && !hucard) {
          canvas.drawRect(
            Rect.fromLTWH(px + step * 0.88, top - height * 0.05, step * 0.24, height * 1.12),
            divider,
          );
        }
      }

      // Subtle embossed hardware model code (never a fake game label).
      final code = is3ds
          ? 'CTR-005'
          : (isDs
              ? 'NTR-005'
              : (style.id == 'switch2'
                  ? 'BEE-006'
                  : (isSwitch ? 'HAC-008' : (isVita ? 'VLJS' : ''))));
      if (code.isNotEmpty && size.width > 48) {
        final tp = TextPainter(
          text: TextSpan(
            text: code,
            style: TextStyle(
              color: (isLight ? Colors.black : Colors.white).withValues(alpha: 0.26),
              fontSize: (size.width * 0.068).clamp(5.0, 14.0),
              fontWeight: FontWeight.w700,
              letterSpacing: 1.0,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, Offset(panel.center.dx - tp.width / 2, panel.top + panel.height * 0.18));
      }
      // Subtle molded bottom insertion guide arrow.
      if (card && size.width > 40) {
        final ay = panel.bottom - panel.height * 0.14;
        final asz = size.width * 0.036;
        final tri = Path()
          ..moveTo(panel.center.dx, ay + asz)
          ..lineTo(panel.center.dx + asz, ay - asz * 0.4)
          ..lineTo(panel.center.dx - asz, ay - asz * 0.4)
          ..close();
        canvas.drawPath(tri, Paint()..color = _shade(bodyColor, 0.72));
      }
      return;
    }

    // Retro cartridge back: recessed molded panel + authentic screw wells +
    // horizontal molding ribs + bottom PCB connector bay.
    final panel = Rect.fromLTRB(
      size.width * 0.12,
      size.height * 0.10,
      size.width * 0.88,
      size.height * 0.70,
    );
    final panelR = Radius.circular(size.width * 0.025);
    canvas.drawRRect(RRect.fromRectAndRadius(panel, panelR), Paint()..color = _shade(bodyColor, 0.86));
    canvas.drawRRect(
      RRect.fromRectAndRadius(panel, panelR),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.7, size.width * 0.008)
        ..color = _shade(bodyColor, 0.68),
    );

    // Subtle molded grip ribs inside upper recess.
    if (size.height > 40) {
      final ribPaint = Paint()
        ..color = _shade(bodyColor, 0.78)
        ..strokeWidth = math.max(0.6, size.height * 0.008);
      for (var i = 1; i <= 3; i++) {
        final y = panel.top + panel.height * (0.18 + i * 0.12);
        canvas.drawLine(Offset(panel.left + panel.width * 0.08, y), Offset(panel.right - panel.width * 0.08, y), ribPaint);
      }
    }

    // Authentic Gamebit / Tri-wing screw placement.
    final sr = (size.width * 0.028).clamp(1.6, 8.0).toDouble();
    final isHandheld = contour == SupportContourKind.gbCart ||
        contour == SupportContourKind.gbcCart ||
        contour == SupportContourKind.gbaCart ||
        style.id == 'gb' ||
        style.id == 'gbc' ||
        style.id == 'gba';
    if (isHandheld) {
      _drawScrew(canvas, Offset(size.width / 2, size.height * 0.78), sr, bodyColor);
    } else if (contour == SupportContourKind.nesCart || style.id == 'nes') {
      _drawScrew(canvas, Offset(size.width * 0.24, size.height * 0.78), sr, bodyColor);
      _drawScrew(canvas, Offset(size.width * 0.50, size.height * 0.78), sr, bodyColor);
      _drawScrew(canvas, Offset(size.width * 0.76, size.height * 0.78), sr, bodyColor);
    } else {
      _drawScrew(canvas, Offset(size.width * 0.22, size.height * 0.78), sr, bodyColor);
      _drawScrew(canvas, Offset(size.width * 0.78, size.height * 0.78), sr, bodyColor);
    }

    // Recessed bottom PCB connector bay.
    final slotInset = contour == SupportContourKind.nesCart ? 0.16 : 0.10;
    final slot = Rect.fromLTRB(
      size.width * slotInset,
      size.height * 0.88,
      size.width * (1.0 - slotInset),
      size.height * 0.985,
    );
    canvas.drawRect(slot, Paint()..color = const Color(0xFF141518));
    if (_bareContacts.contains(style.id) || (silhouette?.hasVisibleBottomPins ?? false)) {
      const count = 16;
      final step = slot.width / count;
      for (var i = 0; i < count; i++) {
        canvas.drawRect(
          Rect.fromLTWH(slot.left + i * step + step * 0.2, slot.top + slot.height * 0.16, step * 0.6, slot.height * 0.72),
          gold,
        );
      }
    } else {
      canvas.drawRect(
        Rect.fromLTRB(slot.left + 4, slot.top + slot.height * 0.42, slot.right - 4, slot.top + slot.height * 0.60),
        Paint()..color = const Color(0xFF1F3828),
      );
    }
  }

  @override
  bool shouldRepaint(_CartridgeBackPainter old) =>
      old.style != style ||
      old.bodyColorOverride != bodyColorOverride ||
      old.cutCornerOverride != cutCornerOverride ||
      old.rightLockTab != rightLockTab ||
      old.topArch != topArch ||
      old.isCardOverride != isCardOverride ||
      old.isHuCardOverride != isHuCardOverride ||
      old.silhouette?.contourKind != silhouette?.contourKind;
}

/// The back of a floppy disk or a cassette (§ 30), drawn and plain: the
/// floppy's metal hub and shutter, the cassette's reels and window.
class GameBoxMediaBack extends StatelessWidget {
  const GameBoxMediaBack({super.key, required this.kind});

  final GameBoxSupportKind kind;

  @override
  Widget build(BuildContext context) =>
      CustomPaint(painter: _MediaBackPainter(kind), child: const SizedBox.expand());
}

class _MediaBackPainter extends CustomPainter {
  _MediaBackPainter(this.kind);
  final GameBoxSupportKind kind;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final metal = Paint()..color = const Color(0xFFA9ADB4);
    if (kind == GameBoxSupportKind.floppy) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(size.width * 0.03)),
        Paint()..color = const Color(0xFF2B2D33),
      );
      canvas.drawRect(Rect.fromLTWH(size.width * 0.28, 0, size.width * 0.46, size.height * 0.30), metal);
      canvas.drawCircle(Offset(size.width / 2, size.height * 0.58), size.width * 0.14, metal);
      canvas.drawCircle(Offset(size.width / 2, size.height * 0.58), size.width * 0.05, Paint()..color = const Color(0xFF55585E));
      return;
    }
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(size.width * 0.04)),
      Paint()..color = const Color(0xFF26272B),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(size.width * 0.22, size.height * 0.3, size.width * 0.56, size.height * 0.24),
        Radius.circular(size.width * 0.02),
      ),
      Paint()..color = const Color(0xFF3B3D44),
    );
    final reel = Paint()..color = const Color(0xFF111114);
    canvas.drawCircle(Offset(size.width * 0.33, size.height * 0.42), size.height * 0.08, reel);
    canvas.drawCircle(Offset(size.width * 0.67, size.height * 0.42), size.height * 0.08, reel);
  }

  @override
  bool shouldRepaint(_MediaBackPainter old) => old.kind != kind;
}

/// The face of a cartridge or card.
///
/// With a `support-2D` scan (a photo of the actual cartridge) the scan is the
/// face. Without it, the console's cartridge shape is drawn with a blank
/// label carrying the known title in plain type.
class GameBoxCartridgeFace extends StatelessWidget {
  const GameBoxCartridgeFace({
    super.key,
    required this.style,
    required this.title,
    this.art,
  });

  final GameBoxCartridgeStyle style;
  final String title;
  final ImageProvider? art;

  @override
  Widget build(BuildContext context) {
    if (art != null) {
      return Image(
        image: art!,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, _, _) => _blank(),
      );
    }
    return _blank();
  }

  Widget _blank() {
    return CustomPaint(
      painter: _CartridgePainter(style),
      child: LayoutBuilder(builder: (context, c) {
        final (l, t, w, h) = style.labelRect;
        final size = (c.maxWidth * 0.075).clamp(5.0, 16.0);
        return Stack(children: [
          Positioned(
            left: c.maxWidth * l,
            top: c.maxHeight * t,
            width: c.maxWidth * w,
            height: c.maxHeight * h,
            child: Padding(
              padding: EdgeInsets.all(size * 0.6),
              child: Center(
                child: Text(
                  title,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: size,
                    color: const Color(0xFF3C3C40),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        ]);
      }),
    );
  }
}

class _CartridgePainter extends CustomPainter {
  _CartridgePainter(this.style);
  final GameBoxCartridgeStyle style;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final radius = Radius.circular(size.width * style.cornerRadius / style.width);
    final body = Path();
    if (style.cutCorner) {
      final cut = size.width * 0.12;
      body
        ..moveTo(rect.left + radius.x, rect.top)
        ..lineTo(rect.right - radius.x, rect.top)
        ..quadraticBezierTo(rect.right, rect.top, rect.right, rect.top + radius.y)
        ..lineTo(rect.right, rect.bottom - cut)
        ..quadraticBezierTo(rect.right, rect.bottom, rect.right - cut, rect.bottom)
        ..lineTo(rect.left + radius.x, rect.bottom)
        ..quadraticBezierTo(rect.left, rect.bottom, rect.left, rect.bottom - radius.y)
        ..lineTo(rect.left, rect.top + radius.y)
        ..quadraticBezierTo(rect.left, rect.top, rect.left + radius.x, rect.top)
        ..close();
    } else {
      body.addRRect(RRect.fromRectAndRadius(rect, radius));
    }
    canvas.drawPath(body, Paint()..color = style.bodyColor);
    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.8, size.width * 0.008)
        ..color = _shade(style.bodyColor, 0.7),
    );
    final (l, t, w, h) = style.labelRect;
    final label = Rect.fromLTWH(
      size.width * l, size.height * t, size.width * w, size.height * h,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(label, Radius.circular(size.width * 0.012)),
      Paint()..color = const Color(0xFFEDEBE6),
    );
    if (style.gripLines > 0) {
      final top = label.bottom + size.height * 0.05;
      final bottom = size.height * 0.95;
      final step = (bottom - top) / (style.gripLines + 1);
      final paint = Paint()
        ..strokeWidth = math.max(0.8, size.height * 0.012)
        ..color = _shade(style.bodyColor, 0.78);
      for (var i = 1; i <= style.gripLines; i++) {
        final y = top + step * i;
        canvas.drawLine(
          Offset(size.width * 0.2, y),
          Offset(size.width * 0.8, y),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_CartridgePainter old) => old.style != style;
}

/// Floppy disk or cassette, always neutral (no label scan is fetched).
class GameBoxMediaFace extends StatelessWidget {
  const GameBoxMediaFace({super.key, required this.kind, required this.title});

  final GameBoxSupportKind kind;
  final String title;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _MediaPainter(kind),
      child: LayoutBuilder(builder: (context, c) {
        final size = (c.maxWidth * 0.07).clamp(5.0, 14.0);
        final top = kind == GameBoxSupportKind.floppy ? 0.42 : 0.14;
        return Padding(
          padding: EdgeInsets.fromLTRB(
            c.maxWidth * 0.16, c.maxHeight * top, c.maxWidth * 0.16, c.maxHeight * 0.1,
          ),
          child: Align(
            alignment: Alignment.topCenter,
            child: Text(
              title,
              maxLines: 2,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: size, color: const Color(0xFF3C3C40)),
            ),
          ),
        );
      }),
    );
  }
}

class _MediaPainter extends CustomPainter {
  _MediaPainter(this.kind);
  final GameBoxSupportKind kind;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    if (kind == GameBoxSupportKind.floppy) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(size.width * 0.03)),
        Paint()..color = const Color(0xFF2B2D33),
      );
      canvas.drawRect(
        Rect.fromLTWH(size.width * 0.28, 0, size.width * 0.46, size.height * 0.30),
        Paint()..color = const Color(0xFFA9ADB4),
      );
      canvas.drawRect(
        Rect.fromLTWH(size.width * 0.12, size.height * 0.40, size.width * 0.76, size.height * 0.56),
        Paint()..color = const Color(0xFFEDEBE6),
      );
    } else {
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(size.width * 0.04)),
        Paint()..color = const Color(0xFF26272B),
      );
      canvas.drawRect(
        Rect.fromLTWH(size.width * 0.1, size.height * 0.1, size.width * 0.8, size.height * 0.5),
        Paint()..color = const Color(0xFFEDEBE6),
      );
      final p = Paint()..color = const Color(0xFF111114);
      canvas.drawCircle(Offset(size.width * 0.33, size.height * 0.42), size.height * 0.08, p);
      canvas.drawCircle(Offset(size.width * 0.67, size.height * 0.42), size.height * 0.08, p);
    }
  }

  @override
  bool shouldRepaint(_MediaPainter old) => old.kind != kind;
}

/// The cover of the game's manual.
///
/// It is the first page of the local PDF, drawn once the box is opened. Until
/// then (or when the page cannot be drawn) the booklet is plain paper with
/// the known title: a stand-in for the real document that exists on the
/// device, never an invented cover.
class GameBoxBookletCover extends StatelessWidget {
  const GameBoxBookletCover({super.key, required this.title, this.page});

  final String title;

  /// First page of the PDF, owned by the caller ([RawImage] keeps a clone).
  final ui.Image? page;

  @override
  Widget build(BuildContext context) {
    final image = page;
    if (image != null) {
      return Stack(fit: StackFit.expand, children: [
        const ColoredBox(color: Color(0xFFF3F0E8)),
        RawImage(image: image, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
        const CustomPaint(painter: _BookletSheenPainter()),
      ]);
    }
    return DecoratedBox(
      decoration: const BoxDecoration(color: Color(0xFFF1EEE6)),
      child: LayoutBuilder(builder: (context, c) {
        final size = (c.maxWidth * 0.085).clamp(5.0, 16.0);
        return Padding(
          padding: EdgeInsets.all(c.maxWidth * 0.1),
          child: Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.menu_book_outlined, size: size * 2.4, color: const Color(0x66302C26)),
              SizedBox(height: size * 0.6),
              Text(
                title,
                textAlign: TextAlign.center,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: size, color: const Color(0xB3302C26), fontWeight: FontWeight.w600),
              ),
            ]),
          ),
        );
      }),
    );
  }
}

/// Faint light across a printed cover, so the paper reads as paper.
class _BookletSheenPainter extends CustomPainter {
  const _BookletSheenPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0x14FFFFFF), Color(0x00FFFFFF), Color(0x0A000000)],
          stops: [0.0, 0.5, 1.0],
        ).createShader(rect),
    );
    // The fold of the stapled spine.
    canvas.drawRect(
      Rect.fromLTWH(0, 0, math.max(1.0, size.width * 0.018), size.height),
      Paint()..color = const Color(0x22000000),
    );
  }

  @override
  bool shouldRepaint(_BookletSheenPainter old) => false;
}

/// Edges and back of the manual: stacked pages, or the stapled spine.
class GameBoxBookletPaperPainter extends CustomPainter {
  const GameBoxBookletPaperPainter({this.spine = false, this.pages = false});

  /// The folded spine with its two staples.
  final bool spine;

  /// The edges of the stacked pages.
  final bool pages;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = spine ? const Color(0xFFE4DFD3) : const Color(0xFFF0ECE3));
    if (pages) {
      final line = Paint()
        ..color = const Color(0x22000000)
        ..strokeWidth = 0.5;
      final horizontal = size.width >= size.height;
      final across = horizontal ? size.height : size.width;
      final n = (across / 1.4).floor().clamp(1, 8);
      for (var i = 1; i < n; i++) {
        final t = across * i / n;
        if (horizontal) {
          canvas.drawLine(Offset(0, t), Offset(size.width, t), line);
        } else {
          canvas.drawLine(Offset(t, 0), Offset(t, size.height), line);
        }
      }
    }
    if (spine && size.height > size.width * 4) {
      final staple = Paint()..color = const Color(0xFF9EA2A8);
      final w = math.max(0.8, size.width * 0.4);
      for (final y in [size.height * 0.24, size.height * 0.76]) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(center: Offset(size.width / 2, y), width: w, height: size.height * 0.08),
            Radius.circular(w / 2),
          ),
          staple,
        );
      }
    }
  }

  @override
  bool shouldRepaint(GameBoxBookletPaperPainter old) => old.spine != spine || old.pages != pages;
}

/// Light on one face of the box (docs/game-box-3d.md § 20), painted over
/// what the face shows.
///
/// [darken] is the shade of the face's orientation (black). [sheen] is the
/// light a glossy or dark material reflects at grazing angles (white), so a
/// black case keeps its volume against a dark background. [rim] is the light
/// caught by the face's borders: the rounded edges of a plastic case, the
/// folds of a cardboard box. Only the borders named are lit, so the narrow
/// facets of a rounded corner do not show stripes.
class GameBoxFaceLight extends CustomPainter {
  const GameBoxFaceLight({
    this.darken = 0,
    this.darkenEnd,
    this.sheen = 0,
    this.rim = 0,
    this.rimWidth = 1,
    this.rimVertical = true,
    this.rimHorizontal = true,
    this.radius = 0,
  });

  final double darken;

  /// [darken] at x = width when it changes across the face (a facet of a
  /// curved surface, § 29): painted as a gradient from [darken] at x = 0.
  final double? darkenEnd;
  final double sheen;
  final double rim;
  final double rimWidth;

  /// Borders at x = 0 and x = width.
  final bool rimVertical;

  /// Borders at y = 0 and y = height.
  final bool rimHorizontal;

  /// Corner radius of the face's outline (logical pixels).
  final double radius;

  bool get isEmpty => darken < 0.004 && (darkenEnd ?? 0) < 0.004 && sheen < 0.004 && rim < 0.01;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final end = darkenEnd;
    if (end != null && (end - darken).abs() >= 0.002) {
      canvas.drawRect(
        rect,
        Paint()
          ..shader = ui.Gradient.linear(rect.centerLeft, rect.centerRight, [
            Color.fromRGBO(0, 0, 0, darken.clamp(0.0, 0.6)),
            Color.fromRGBO(0, 0, 0, end.clamp(0.0, 0.6)),
          ]),
      );
    } else if (darken >= 0.004) {
      canvas.drawRect(rect, Paint()..color = Color.fromRGBO(0, 0, 0, darken.clamp(0.0, 0.6)));
    }
    if (sheen >= 0.004) {
      // Stronger toward the top left, where the light comes from.
      canvas.drawRect(
        rect,
        Paint()
          ..shader = ui.Gradient.linear(
            rect.topLeft,
            rect.bottomRight,
            [
              Color.fromRGBO(255, 255, 255, (sheen * 1.25).clamp(0.0, 0.5)),
              Color.fromRGBO(255, 255, 255, (sheen * 0.75).clamp(0.0, 0.5)),
            ],
          ),
      );
    }
    if (rim < 0.01 || size.width <= 0 || size.height <= 0) return;
    final w = rimWidth.clamp(0.5, math.max(0.5, math.min(size.width, size.height) * 0.25)).toDouble();
    final soft = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = w * 2.4
      ..color = Color.fromRGBO(255, 255, 255, (rim * 0.3).clamp(0.0, 1.0));
    final sharp = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = w
      ..color = Color.fromRGBO(255, 255, 255, rim.clamp(0.0, 1.0));
    if (rimVertical && rimHorizontal) {
      final r = RRect.fromRectAndRadius(rect.deflate(w / 2), Radius.circular(math.max(0, radius - w / 2)));
      canvas.drawRRect(r, soft);
      canvas.drawRRect(r, sharp);
      return;
    }
    for (final paint in [soft, sharp]) {
      final i = paint.strokeWidth / 2;
      if (rimVertical) {
        canvas.drawLine(Offset(i, 0), Offset(i, size.height), paint);
        canvas.drawLine(Offset(size.width - i, 0), Offset(size.width - i, size.height), paint);
      }
      if (rimHorizontal) {
        canvas.drawLine(Offset(0, i), Offset(size.width, i), paint);
        canvas.drawLine(Offset(0, size.height - i), Offset(size.width, size.height - i), paint);
      }
    }
  }

  @override
  bool shouldRepaint(GameBoxFaceLight old) =>
      old.darken != darken || old.darkenEnd != darkenEnd || old.sheen != sheen || old.rim != rim ||
      old.rimWidth != rimWidth ||
      old.rimVertical != rimVertical || old.rimHorizontal != rimHorizontal || old.radius != radius;
}

/// Verified details of a game that a reconstructed back may show.
@immutable
class GameBoxBackDetails {
  const GameBoxBackDetails({
    required this.title,
    this.platform = '',
    this.year = '',
    this.developer = '',
    this.publisher = '',
    this.genre = '',
    this.players = '',
    this.summary = '',
    this.screenshot,
    this.screenshotAspect,
  });

  final String title;
  final String platform;
  final String year;
  final String developer;
  final String publisher;
  final String genre;
  final String players;
  final String summary;
  final ImageProvider? screenshot;

  /// Width / height of [screenshot], when known.
  final double? screenshotAspect;

  /// Year, studio, publisher and genre, without repeats or empty values.
  String get facts {
    final seen = <String>{};
    final parts = <String>[];
    for (final v in [year, developer, publisher, genre]) {
      final t = v.trim();
      if (t.isEmpty || t == '0' || !seen.add(t.toLowerCase())) continue;
      parts.add(t);
    }
    return parts.join(' · ');
  }

  @override
  bool operator ==(Object other) =>
      other is GameBoxBackDetails &&
      other.title == title &&
      other.platform == platform &&
      other.year == year &&
      other.developer == developer &&
      other.publisher == publisher &&
      other.genre == genre &&
      other.players == players &&
      other.summary == summary &&
      other.screenshot == screenshot &&
      other.screenshotAspect == screenshotAspect;

  @override
  int get hashCode => Object.hash(
      title, platform, year, developer, publisher, genre, players, summary, screenshot, screenshotAspect);
}

/// A back composed from the game's verified details when no authentic back
/// exists (docs/game-box-3d.md § 21): plain colours taken from the cover,
/// the title, a screenshot and the summary when the library has them, the
/// facts of the game, and a label that says it is a reconstruction. It
/// imitates no print and invents nothing.
class GameBoxComposedBack extends StatelessWidget {
  const GameBoxComposedBack({
    super.key,
    required this.color,
    required this.details,
    required this.label,
    this.compact = false,
  });

  /// Average colour of the cover's border (or the case's print colour).
  final Color color;
  final GameBoxBackDetails details;

  /// « Verso reconstitué » in the player's language.
  final String label;
  final bool compact;

  /// The sheet's colour: the cover's own tone, quietened for reading.
  static Color sheetOf(Color cover) => cover.computeLuminance() > 0.42
      ? Color.lerp(cover, const Color(0xFFF2F1EE), 0.62)!
      : Color.lerp(cover, const Color(0xFF101114), 0.5)!;

  @override
  Widget build(BuildContext context) {
    final sheet = sheetOf(color);
    final ink = _onColor(sheet);
    return ColoredBox(
      color: sheet,
      child: LayoutBuilder(builder: (context, c) {
        final w = c.maxWidth, h = c.maxHeight;
        if (!w.isFinite || !h.isFinite || w < 24 || h < 24) return const SizedBox.expand();
        final unit = math.min(w, h);
        final pad = unit * 0.07;
        final titleSize = (unit * 0.075).clamp(6.0, 22.0).toDouble();
        final bodySize = (unit * 0.04).clamp(4.5, 13.0).toDouble();
        final labelSize = (unit * 0.034).clamp(4.0, 11.0).toDouble();
        final wide = w > h * 1.15;
        final shot = details.screenshot;
        final aspect = (details.screenshotAspect ?? 4 / 3).clamp(0.5, 2.4).toDouble();
        Widget? picture;
        if (shot != null && !compact) {
          picture = AspectRatio(
            aspectRatio: aspect,
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(border: Border.all(color: ink.withValues(alpha: 0.25), width: 1)),
              child: Image(
                image: shot,
                fit: BoxFit.contain,
                filterQuality: FilterQuality.medium,
                excludeFromSemantics: true,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
          );
        }
        final title = Text(
          details.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: titleSize, fontWeight: FontWeight.w800, color: ink, height: 1.1),
        );
        final facts = details.facts;
        final summary = details.summary.trim();
        final text = <Widget>[
          if (summary.isNotEmpty && !compact)
            Expanded(
              child: Text(
                summary,
                overflow: TextOverflow.fade,
                style: TextStyle(fontSize: bodySize, color: ink.withValues(alpha: 0.86), height: 1.3),
              ),
            )
          else
            const Spacer(),
          if (facts.isNotEmpty) ...[
            SizedBox(height: pad * 0.4),
            Text(
              facts,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: bodySize * 0.92, color: ink.withValues(alpha: 0.72)),
            ),
          ],
          if (details.players.trim().isNotEmpty && details.players.trim() != '0') ...[
            SizedBox(height: pad * 0.25),
            Row(children: [
              Icon(Icons.person_outline, size: bodySize * 1.2, color: ink.withValues(alpha: 0.72)),
              SizedBox(width: bodySize * 0.3),
              Text(details.players.trim(),
                  style: TextStyle(fontSize: bodySize * 0.92, color: ink.withValues(alpha: 0.72))),
            ]),
          ],
        ];
        final footer = Row(children: [
          if (details.platform.isNotEmpty)
            Expanded(
              child: Text(
                details.platform,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: labelSize, color: ink.withValues(alpha: 0.6), fontWeight: FontWeight.w600),
              ),
            )
          else
            const Spacer(),
          DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(color: ink.withValues(alpha: 0.45), width: 1),
              borderRadius: BorderRadius.circular(labelSize),
            ),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: labelSize * 0.7, vertical: labelSize * 0.25),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.info_outline, size: labelSize * 1.15, color: ink.withValues(alpha: 0.75)),
                SizedBox(width: labelSize * 0.35),
                Text(label, style: TextStyle(fontSize: labelSize, color: ink.withValues(alpha: 0.85))),
              ]),
            ),
          ),
        ]);
        final Widget body;
        if (wide && picture != null) {
          body = Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: (w - 2 * pad) * 0.42, child: picture),
            SizedBox(width: pad),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                title,
                SizedBox(height: pad * 0.5),
                ...text,
              ]),
            ),
          ]);
        } else {
          body = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            title,
            if (picture != null) ...[
              SizedBox(height: pad * 0.6),
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: h * 0.34),
                child: Center(child: picture),
              ),
            ],
            SizedBox(height: pad * 0.6),
            ...text,
          ]);
        }
        return Padding(
          padding: EdgeInsets.all(pad),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(child: body),
            SizedBox(height: pad * 0.5),
            footer,
          ]),
        );
      }),
    );
  }
}

Color _onColor(Color c) =>
    c.computeLuminance() > 0.45 ? const Color(0xFF1E1E22) : const Color(0xFFF4F4F6);

Color _lift(Color c, double k) => Color.lerp(c, const Color(0xFFFFFFFF), k)!;

Color _shade(Color c, double k) => Color.from(
      alpha: c.a,
      red: (c.r * k).clamp(0.0, 1.0),
      green: (c.g * k).clamp(0.0, 1.0),
      blue: (c.b * k).clamp(0.0, 1.0),
    );
