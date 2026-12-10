import 'package:flutter/material.dart';

import '../themes/chrome_surface.dart';
import 'glass/glass_surface.dart';

/// Lightweight theme-adaptive glass container.
///
/// Kept for the existing call sites; it is a thin facade over [GlassSurface],
/// so every NeoGlass panel follows the Liquid Glass tokens (interface style,
/// transparency, blur, rim, sheen and performance budget) at once.
class NeoGlass extends StatelessWidget {
  final Widget child;
  final BorderRadius borderRadius;
  final GlassSurfaceRole role;
  final Gradient? gradient;
  final EdgeInsetsGeometry? padding;
  final List<BoxShadow>? boxShadow;
  final double borderWidth;

  /// Disables the BackdropFilter for surfaces rendered many times at once
  /// (for example the systems grid). Transparency + rim still provide the
  /// glass appearance without forcing a separate blur pass per item.
  final bool enableBackdropBlur;

  /// The diagonal sheen is intentionally optional on dense grids. Large chrome
  /// surfaces keep it by default.
  final bool showSheen;

  const NeoGlass({
    super.key,
    required this.child,
    required this.borderRadius,
    this.role = GlassSurfaceRole.panel,
    this.gradient,
    this.padding,
    this.boxShadow,
    this.borderWidth = 1.0,
    this.enableBackdropBlur = true,
    this.showSheen = true,
  });

  static GlassRole roleOf(GlassSurfaceRole role) => switch (role) {
    GlassSurfaceRole.panel => GlassRole.panel,
    GlassSurfaceRole.rail => GlassRole.rail,
    GlassSurfaceRole.modal => GlassRole.modal,
    GlassSurfaceRole.chrome => GlassRole.chrome,
    GlassSurfaceRole.pill => GlassRole.pill,
    GlassSurfaceRole.card => GlassRole.card,
  };

  /// Specular rim width for upstream NeoStation surfaces (`0` in minimal style
  /// or when glass intensity is turned all the way down).
  static double borderWidthOf(BuildContext context, {double? override}) {
    if (override != null) return override;
    final glass = LiquidGlassTheme.of(context);
    if (glass.style == InterfaceStyle.minimal ||
        glass.settings.glassIntensity <= 0) {
      return 0.0;
    }
    return (1.2 + glass.settings.glassIntensity * 1.2).clamp(0.8, 2.2);
  }

  @override
  Widget build(BuildContext context) {
    final glass = GlassSurface(
      role: roleOf(role),
      radius: borderRadius,
      gradient: gradient,
      padding: padding,
      borderWidth: borderWidth,
      blur: enableBackdropBlur,
      showSheen: showSheen,
      // Callers that pass their own shadow keep it; the others get none, as
      // before.
      shadow: GlassShadow.none,
      child: child,
    );
    if (boxShadow == null || boxShadow!.isEmpty) return glass;
    final depth = LiquidGlassTheme.of(context).depthScale;
    if (depth <= 0) return glass;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        boxShadow: [
          for (final shadow in boxShadow!)
            shadow.copyWith(
              color: shadow.color.withValues(
                alpha: (shadow.color.a * depth).clamp(0.0, 1.0),
              ),
            ),
        ],
      ),
      child: glass,
    );
  }
}

/// Paints only the upstream NeoStation specular rim over [child], tracing the
/// outer edge without blurring or tinting the interior.
class NeoGlassRim extends StatelessWidget {
  const NeoGlassRim({
    super.key,
    required this.child,
    required this.cornerRadius,
    this.borderWidth,
    this.intensity = 1,
  });

  final Widget child;
  final double cornerRadius;
  final double? borderWidth;
  final double intensity;

  @override
  Widget build(BuildContext context) {
    final width = NeoGlass.borderWidthOf(context, override: borderWidth);
    return CustomPaint(
      foregroundPainter: (intensity > 0 && width > 0)
          ? _NeoGlassRimPainter(
              cornerRadius: cornerRadius,
              intensity: intensity,
              strokeWidth: width,
              ink: _neoGlassRimInk(context),
            )
          : null,
      child: child,
    );
  }
}

Color? _neoGlassRimInk(BuildContext context) {
  final theme = Theme.of(context);
  return theme.scaffoldBackgroundColor.computeLuminance() > 0.4
      ? theme.colorScheme.onSurface
      : null;
}

class _NeoGlassRimPainter extends CustomPainter {
  _NeoGlassRimPainter({
    required this.cornerRadius,
    required this.intensity,
    required this.strokeWidth,
    this.ink,
  }) : _colors = ink == null
           ? [
               Colors.white.withValues(alpha: 0.10 * intensity),
               Colors.white.withValues(alpha: 0.06 * intensity),
               Colors.white.withValues(alpha: 0.015 * intensity),
             ]
           : [
               ink.withValues(alpha: 0.22 * intensity),
               ink.withValues(alpha: 0.16 * intensity),
               ink.withValues(alpha: 0.12 * intensity),
             ];

  final double cornerRadius;
  final double intensity;
  final double strokeWidth;
  final Color? ink;
  final List<Color> _colors;

  @override
  void paint(Canvas canvas, Size size) {
    if (intensity <= 0 || strokeWidth <= 0) return;
    final extent = strokeWidth / 2;
    final rect = (Offset.zero & size).inflate(extent);
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(cornerRadius + extent)),
      );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..isAntiAlias = true
        ..blendMode = ink == null ? BlendMode.plus : BlendMode.srcOver
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: _colors,
          stops: const [0.0, 0.60, 1.0],
        ).createShader(Offset.zero & size),
    );
  }

  @override
  bool shouldRepaint(_NeoGlassRimPainter old) =>
      old.cornerRadius != cornerRadius ||
      old.intensity != intensity ||
      old.strokeWidth != strokeWidth ||
      old.ink != ink;
}
