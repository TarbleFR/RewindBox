import 'dart:math' as math;
import 'package:flutter/material.dart';

/// Vector icon matching RewindBox's Network (Netplay) symbol:
/// clean 1:1 rounded-outline network globe matching RewindBox's UI & HUD style.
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

  @override
  void paint(Canvas canvas, Size size) {
    final s = math.min(size.width, size.height) / 24.0;
    final ox = (size.width - 24.0 * s) * 0.5;
    final oy = (size.height - 24.0 * s) * 0.5;
    final cx = ox + 12.0 * s;
    final cy = oy + 12.0 * s;
    final r = 9.1 * s;
    final rx = 4.5 * s;
    final latDy = 3.5 * s;
    final latDx = math.sqrt(r * r - latDy * latDy);

    final outerPaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.65 * s
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    final innerPaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.45 * s
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    canvas.drawCircle(Offset(cx, cy), r, outerPaint);
    canvas.drawOval(
      Rect.fromCenter(center: Offset(cx, cy), width: rx * 2.0, height: r * 2.0),
      innerPaint,
    );
    canvas.drawLine(
      Offset(cx - latDx, cy - latDy),
      Offset(cx + latDx, cy - latDy),
      innerPaint,
    );
    canvas.drawLine(
      Offset(cx - latDx, cy + latDy),
      Offset(cx + latDx, cy + latDy),
      innerPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _DolphinNetPlayIconPainter oldDelegate) =>
      oldDelegate.color != color;
}
