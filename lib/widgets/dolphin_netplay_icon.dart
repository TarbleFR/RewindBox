import 'dart:math' as math;
import 'package:flutter/material.dart';

/// Vector icon matching RewindBox's multiplayer (Dolphin Netplay) symbol:
/// two linked rounded controllers with D-pad, diagonal buttons, bar and center node.
class DolphinNetPlayIcon extends StatelessWidget {
  final double size;
  final Color? color;

  const DolphinNetPlayIcon({
    super.key,
    this.size = 22,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final resolved = color ?? IconTheme.of(context).color ?? Colors.white;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _DolphinNetPlayIconPainter(resolved),
      ),
    );
  }
}

class _DolphinNetPlayIconPainter extends CustomPainter {
  final Color color;

  const _DolphinNetPlayIconPainter(this.color);

  static void _appendGamepad(Path path, double ox, double oy, double s) {
    final r = 10.6 * s;
    final lx = ox + r;
    final rx = ox + 35.0 * s - r;
    final cy = oy + 11.0 * s;
    final topY = cy - r;
    final midX = (lx + rx) * 0.5;
    final notchY = cy + 6.8 * s;

    final body = Path()
      ..moveTo(lx, topY)
      ..lineTo(rx, topY)
      ..arcTo(
        Rect.fromCircle(center: Offset(rx, cy), radius: r),
        -math.pi / 2,
        math.pi + 0.35,
        false,
      )
      ..quadraticBezierTo(
        midX,
        notchY,
        lx + r * math.sin(0.35),
        cy + r * math.cos(0.35),
      )
      ..arcTo(
        Rect.fromCircle(center: Offset(lx, cy), radius: r),
        math.pi / 2 - 0.35,
        math.pi + 0.35,
        false,
      )
      ..close();
    path.addPath(body, Offset.zero);

    // D-pad cutout (non-overlapping 12-vertex cross with rounded outer ends).
    final dcx = ox + 10.2 * s;
    final dcy = cy + 0.2 * s;
    final hl = 5.3 * s;
    final ht = 1.6 * s;
    final cr = math.min(ht * 0.8, 1.44 * s);
    final pts = <Offset>[
      Offset(dcx - ht, dcy - hl),
      Offset(dcx + ht, dcy - hl),
      Offset(dcx + ht, dcy - ht),
      Offset(dcx + hl, dcy - ht),
      Offset(dcx + hl, dcy + ht),
      Offset(dcx + ht, dcy + ht),
      Offset(dcx + ht, dcy + hl),
      Offset(dcx - ht, dcy + hl),
      Offset(dcx - ht, dcy + ht),
      Offset(dcx - hl, dcy + ht),
      Offset(dcx - hl, dcy - ht),
      Offset(dcx - ht, dcy - ht),
    ];
    final cross = Path();
    for (var i = 0; i < 12; i++) {
      final prev = pts[(i + 11) % 12];
      final curr = pts[i];
      final next = pts[(i + 1) % 12];
      final outer =
          i == 0 || i == 1 || i == 3 || i == 4 || i == 6 || i == 7 || i == 9 || i == 10;
      if (!outer) {
        if (i == 0) {
          cross.moveTo(curr.dx, curr.dy);
        } else {
          cross.lineTo(curr.dx, curr.dy);
        }
        continue;
      }
      final v1 = curr - prev;
      final v2 = next - curr;
      final l1 = v1.distance;
      final l2 = v2.distance;
      final p1 = Offset(curr.dx - (v1.dx / l1) * cr, curr.dy - (v1.dy / l1) * cr);
      final p2 = Offset(curr.dx + (v2.dx / l2) * cr, curr.dy + (v2.dy / l2) * cr);
      if (i == 0) {
        cross.moveTo(p1.dx, p1.dy);
      } else {
        cross.lineTo(p1.dx, p1.dy);
      }
      cross.quadraticBezierTo(curr.dx, curr.dy, p2.dx, p2.dy);
    }
    cross.close();
    path.addPath(cross, Offset.zero);

    // Two diagonal face buttons.
    path.addOval(
      Rect.fromCircle(center: Offset(ox + 22.0 * s, cy + 2.4 * s), radius: 2.35 * s),
    );
    path.addOval(
      Rect.fromCircle(center: Offset(ox + 28.0 * s, cy - 0.8 * s), radius: 2.75 * s),
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    const canvasW = 84.0;
    const canvasH = 24.0;
    final s = math.min(size.width / canvasW, size.height / canvasH);
    final ox = (size.width - canvasW * s) * 0.5;
    final oy = (size.height - canvasH * s) * 0.5;

    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    final cy = oy + 12.0 * s;
    final barH = 3.4 * s;
    canvas.drawRect(
      Rect.fromLTWH(ox + 33.5 * s, cy - barH * 0.5, 17.0 * s, barH),
      paint,
    );
    canvas.drawCircle(Offset(ox + 42.0 * s, cy), 4.4 * s, paint);

    final pads = Path()..fillType = PathFillType.evenOdd;
    _appendGamepad(pads, ox, oy + 1.0 * s, s);
    _appendGamepad(pads, ox + 49.0 * s, oy + 1.0 * s, s);
    canvas.drawPath(pads, paint);
  }

  @override
  bool shouldRepaint(covariant _DolphinNetPlayIconPainter oldDelegate) =>
      oldDelegate.color != color;
}
