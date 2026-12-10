import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:neostation/l10n/physical_media_locale.dart';
import 'package:neostation/services/physical_media/physical_media_catalog.dart';
import 'package:neostation/services/physical_media/physical_media_resolver.dart';

/// Renders a game on its authentic physical medium (cartridge, game card,
/// CD, DVD, GameCube 80 mm mini-DVD, Dreamcast GD-ROM, Blu-ray, PSP UMD,
/// HuCard, floppy disk, cassette, arcade board, or digital-only module).
///
/// All silhouettes are 100% original RewindBox procedural Dart/Flutter geometry
/// (GPL-3.0-or-later), explicitly replacing Cartouche's non-reusable `n64_cart`
/// meshes while preserving authorized `support2d` scans and user custom images.
class PhysicalMediaWidget extends StatelessWidget {
  const PhysicalMediaWidget({
    super.key,
    required this.identity,
    required this.title,
    this.decodeWidth = 512,
    this.compact = false,
    this.spinTurns = 0.0,
    this.showShadow = true,
    this.artOverride,
    this.useIdentityArt = true,
    this.fillSurface = false,
  });

  final PhysicalMediaIdentity identity;
  final String title;
  final int? decodeWidth;
  final bool compact;
  final double spinTurns;
  final bool showShadow;

  /// Optional pre-decoded, validated image provider (used inside 3D game boxes
  /// so the box's media checker and decode budgets stay authoritative).
  final ImageProvider? artOverride;

  /// Whether to load [PhysicalMediaIdentity.supportImagePath] when
  /// [artOverride] is null.
  final bool useIdentityArt;

  /// When true, fills the caller's exact surface bounds without an extra
  /// [AspectRatio] wrapper or secondary mini-disc scale reduction (the 3D
  /// [GameBoxModel] face already carries the exact millimeter size).
  final bool fillSurface;

  ImageProvider? _artProvider() {
    if (artOverride != null) return artOverride;
    if (!useIdentityArt) return null;
    final path = identity.supportImagePath;
    if (path == null || path.isEmpty) return null;
    final base = FileImage(File(path));
    final cap = decodeWidth;
    if (cap != null && cap > 0) {
      return ResizeImage(base, width: cap);
    }
    return base;
  }

  @override
  Widget build(BuildContext context) {
    final kind = identity.mediumKind;
    final art = _artProvider();
    final content = switch (kind) {
      PhysicalMediumKind.cd ||
      PhysicalMediumKind.dvd ||
      PhysicalMediumKind.miniDvd ||
      PhysicalMediumKind.gdRom ||
      PhysicalMediumKind.bluRay =>
        _OpticalDiscView(
          identity: identity,
          title: title,
          art: art,
          compact: compact,
          spinTurns: spinTurns,
          fillSurface: fillSurface,
        ),
      PhysicalMediumKind.umd => _UmdShellView(
          identity: identity,
          title: title,
          art: art,
          compact: compact,
          spinTurns: spinTurns,
        ),
      PhysicalMediumKind.digital => _DigitalModuleView(
          identity: identity,
          title: title,
          art: art,
          compact: compact,
        ),
      PhysicalMediumKind.floppyDisk || PhysicalMediumKind.cassette =>
        _MagneticMediaView(
          identity: identity,
          title: title,
          art: art,
          compact: compact,
        ),
      PhysicalMediumKind.arcadeBoard => _ArcadeBoardView(
          identity: identity,
          title: title,
          art: art,
          compact: compact,
        ),
      PhysicalMediumKind.cartridge ||
      PhysicalMediumKind.gameCard ||
      PhysicalMediumKind.huCard =>
        _CartridgeOrCardView(
          identity: identity,
          title: title,
          art: art,
          compact: compact,
        ),
    };

    final body = showShadow
        ? DecoratedBox(
            decoration: BoxDecoration(
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: compact ? 0.22 : 0.34),
                  blurRadius: compact ? 4 : 12,
                  offset: Offset(0, compact ? 2 : 5),
                ),
              ],
            ),
            child: content,
          )
        : content;

    if (fillSurface) {
      return RepaintBoundary(child: body);
    }

    return RepaintBoundary(
      child: AspectRatio(
        aspectRatio: identity.mediumShape.aspectRatio,
        child: body,
      ),
    );
  }
}

/// Library card presenting a game on its original physical medium with an
/// edition badge and optional provenance/credits sheet trigger.
class PhysicalMediaCard extends StatelessWidget {
  const PhysicalMediaCard({
    super.key,
    required this.identity,
    required this.title,
    this.isSelected = false,
    this.isFavorite = false,
    this.decodeWidth = 512,
    this.compact = false,
    this.onShowProvenance,
  });

  final PhysicalMediaIdentity identity;
  final String title;
  final bool isSelected;
  final bool isFavorite;
  final int? decodeWidth;
  final bool compact;
  final VoidCallback? onShowProvenance;

  @override
  Widget build(BuildContext context) {
    final accent = identity.consoleProfile.consoleAccentColor;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Center(
          child: Padding(
            padding: EdgeInsets.all(compact ? 4 : 10),
            child: PhysicalMediaWidget(
              identity: identity,
              title: title,
              decodeWidth: decodeWidth,
              compact: compact,
            ),
          ),
        ),
        if (!compact)
          Positioned(
            left: 8,
            bottom: 8,
            child: _MediumPill(
              label: identity.mediumKind.shortBadge,
              accent: accent,
              isDigital: identity.isDigitalOnly,
              onTap: onShowProvenance,
            ),
          ),
        if (isFavorite)
          Positioned(
            top: compact ? 4 : 8,
            right: compact ? 4 : 8,
            child: Container(
              width: compact ? 22 : 30,
              height: compact ? 22 : 30,
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.48),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.favorite_rounded,
                size: compact ? 12 : 16,
                color: Colors.redAccent,
              ),
            ),
          ),
      ],
    );
  }
}

class _MediumPill extends StatelessWidget {
  const _MediumPill({
    required this.label,
    required this.accent,
    required this.isDigital,
    this.onTap,
  });

  final String label;
  final Color accent;
  final bool isDigital;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.62),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: accent.withValues(alpha: 0.72),
          width: 1,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isDigital ? Icons.cloud_done_outlined : Icons.album_outlined,
            size: 11,
            color: accent,
          ),
          const SizedBox(width: 4),
          Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 9.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.6,
            ),
          ),
          if (onTap != null) ...[
            const SizedBox(width: 3),
            const Icon(
              Icons.info_outline_rounded,
              size: 11,
              color: Colors.white70,
            ),
          ],
        ],
      ),
    );
    if (onTap == null) return pill;
    return Tooltip(
      message: PhysicalMediaLocale.text(
        context,
        PhysicalMediaLocale.provenanceTitle,
      ),
      child: GestureDetector(
        onTap: onTap,
        child: pill,
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// 1. Cartridges, Game Cards & HuCards
// -----------------------------------------------------------------------------

class _CartridgeOrCardView extends StatelessWidget {
  const _CartridgeOrCardView({
    required this.identity,
    required this.title,
    required this.art,
    required this.compact,
  });

  final PhysicalMediaIdentity identity;
  final String title;
  final ImageProvider? art;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final shape = identity.mediumShape;
    final (l, t, w, h) = shape.labelRect;
    return CustomPaint(
      painter: _CartridgeShellPainter(
        shape: shape,
        kind: identity.mediumKind,
        compact: compact,
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final lw = constraints.maxWidth * w;
          final lh = constraints.maxHeight * h;
          final labelRadius = math.max(2.0, constraints.maxWidth * 0.025);
          return Stack(
            children: [
              Positioned(
                left: constraints.maxWidth * l,
                top: constraints.maxHeight * t,
                width: lw,
                height: lh,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(labelRadius),
                  child: art != null
                      ? Image(
                          image: art!,
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                          filterQuality: FilterQuality.medium,
                          errorBuilder: (_, _, _) => _GenericLabel(
                            identity: identity,
                            title: title,
                            compact: compact,
                          ),
                        )
                      : _GenericLabel(
                          identity: identity,
                          title: title,
                          compact: compact,
                        ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _CartridgeShellPainter extends CustomPainter {
  const _CartridgeShellPainter({
    required this.shape,
    required this.kind,
    required this.compact,
  });

  final MediumShapeSpec shape;
  final PhysicalMediumKind kind;
  final bool compact;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final r = (size.width * shape.cornerRadiusMm / shape.widthMm)
        .clamp(2.0, size.width * 0.2);
    final body = _buildShellPath(size, r);

    // Molded shell gradient (top-left studio highlight to darker base).
    final basePaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          _lift(shape.bodyColor, 0.14),
          shape.bodyColor,
          _shade(shape.bodyColor, 0.78),
        ],
        stops: const [0.0, 0.48, 1.0],
      ).createShader(rect);
    canvas.drawPath(body, basePaint);

    // N64 original RewindBox sculpted flank channels.
    if (shape.shapeId == 'n64_rewindbox_original') {
      final channelPaint = Paint()
        ..color = _shade(shape.bodyColor, 0.84)
        ..style = PaintingStyle.fill;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(size.width * 0.04, size.height * 0.24, size.width * 0.10, size.height * 0.64),
          Radius.circular(size.width * 0.03),
        ),
        channelPaint,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(size.width * 0.86, size.height * 0.24, size.width * 0.10, size.height * 0.64),
          Radius.circular(size.width * 0.03),
        ),
        channelPaint,
      );
    }

    // NES vertical grip steps along the left flank.
    if (shape.shapeId == 'nes_cart') {
      final stripRect = Rect.fromLTWH(
        size.width * 0.07,
        0,
        size.width * 0.14,
        size.height * 0.88,
      );
      canvas.drawRect(stripRect, Paint()..color = _shade(shape.bodyColor, 0.82));
    }

    // Recessed label cavity frame.
    final (l, t, w, h) = shape.labelRect;
    final labelRect = Rect.fromLTWH(
      size.width * l,
      size.height * t,
      size.width * w,
      size.height * h,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        labelRect.inflate(math.max(1.0, size.width * 0.012)),
        Radius.circular(math.max(2.0, size.width * 0.03)),
      ),
      Paint()..color = _shade(shape.bodyColor, 0.72),
    );

    // Molded grip ridges.
    if (shape.gripRidges > 0 && !compact) {
      final ridgePaint = Paint()
        ..strokeWidth = math.max(1.0, size.height * 0.014)
        ..strokeCap = StrokeCap.round
        ..color = _shade(shape.bodyColor, 0.68);
      if (shape.cutCorner) {
        // Game Boy top horizontal grip lines above label.
        for (var i = 0; i < shape.gripRidges; i++) {
          final y = size.height * (0.06 + i * 0.042);
          canvas.drawLine(
            Offset(size.width * 0.08, y),
            Offset(size.width * 0.78, y),
            ridgePaint,
          );
        }
      } else {
        final top = math.min(size.height * 0.82, labelRect.bottom + size.height * 0.04);
        final bottom = size.height * 0.94;
        if (bottom > top) {
          final step = (bottom - top) / (shape.gripRidges + 1);
          for (var i = 1; i <= shape.gripRidges; i++) {
            final y = top + step * i;
            canvas.drawLine(
              Offset(size.width * 0.24, y),
              Offset(size.width * 0.76, y),
              ridgePaint,
            );
          }
        }
      }
    }

    // Exposed edge connector fingers (HuCard / PCB).
    if (shape.showConnectorPins) {
      final pinArea = Rect.fromLTWH(
        size.width * 0.14,
        size.height * 0.82,
        size.width * 0.72,
        size.height * 0.13,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(pinArea, Radius.circular(size.width * 0.015)),
        Paint()..color = const Color(0xFF1F242D),
      );
      final pinPaint = Paint()..color = const Color(0xFFD6B25E);
      const pinCount = 12;
      final pinW = pinArea.width / (pinCount * 1.55);
      for (var i = 0; i < pinCount; i++) {
        final px = pinArea.left + pinW * 0.5 + i * (pinArea.width / pinCount);
        canvas.drawRect(
          Rect.fromLTWH(px, pinArea.top + 2, pinW * 0.72, pinArea.height - 4),
          pinPaint,
        );
      }
    }

    // Crisp rim highlight.
    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.0, size.width * 0.014)
        ..color = _lift(shape.bodyColor, 0.28).withValues(alpha: 0.65),
    );
  }

  Path _buildShellPath(Size size, double r) {
    final w = size.width;
    final h = size.height;
    final path = Path();
    if (shape.cutCorner) {
      final cut = w * 0.15;
      path
        ..moveTo(r, 0)
        ..lineTo(w - cut, 0)
        ..lineTo(w, cut)
        ..lineTo(w, h - r)
        ..quadraticBezierTo(w, h, w - r, h)
        ..lineTo(r, h)
        ..quadraticBezierTo(0, h, 0, h - r)
        ..lineTo(0, r)
        ..quadraticBezierTo(0, 0, r, 0)
        ..close();
      return path;
    }
    if (shape.rightLockTab) {
      // Authentic Nintendo 3DS top-right asymmetrical protrusion tab.
      final tabW = w * 0.11;
      final tabH = h * 0.13;
      final bodyRight = w - tabW;
      path
        ..moveTo(r, 0)
        ..lineTo(w - r * 0.6, 0)
        ..quadraticBezierTo(w, 0, w, r * 0.6)
        ..lineTo(w, tabH)
        ..lineTo(bodyRight, tabH)
        ..lineTo(bodyRight, h - r)
        ..quadraticBezierTo(bodyRight, h, bodyRight - r, h)
        ..lineTo(r, h)
        ..quadraticBezierTo(0, h, 0, h - r)
        ..lineTo(0, r)
        ..quadraticBezierTo(0, 0, r, 0)
        ..close();
      return path;
    }
    if (shape.topArch) {
      // Original RewindBox curved-shoulder shell (N64 Game Pak, SFC/PAL SNES, MD).
      final arch = h * 0.14;
      path
        ..moveTo(0, arch)
        ..quadraticBezierTo(w * 0.5, -arch * 0.55, w, arch)
        ..lineTo(w, h - r)
        ..quadraticBezierTo(w, h, w - r, h)
        ..lineTo(r, h)
        ..quadraticBezierTo(0, h, 0, h - r)
        ..close();
      return path;
    }
    path.addRRect(RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(r)));
    return path;
  }

  @override
  bool shouldRepaint(_CartridgeShellPainter old) =>
      old.shape != shape || old.kind != kind || old.compact != compact;
}

class _GenericLabel extends StatelessWidget {
  const _GenericLabel({
    required this.identity,
    required this.title,
    required this.compact,
  });

  final PhysicalMediaIdentity identity;
  final String title;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final accent = identity.mediumShape.accentColor;
    final badge = identity.mediumKind.shortBadge;
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFFF6F4EE), Color(0xFFE7E4DC)],
        ),
      ),
      child: LayoutBuilder(
        builder: (context, c) {
          final bandH = (c.maxHeight * 0.22).clamp(6.0, 26.0);
          final titleSize = (c.maxWidth * 0.115).clamp(5.5, 16.0);
          final metaSize = (c.maxWidth * 0.075).clamp(4.5, 10.0);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                height: bandH,
                color: accent,
                padding: const EdgeInsets.symmetric(horizontal: 4),
                alignment: Alignment.center,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    identity.consoleDisplayName.toUpperCase(),
                    maxLines: 1,
                    style: TextStyle(
                      color: _contrastInk(accent),
                      fontSize: metaSize + 1,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.6,
                    ),
                  ),
                ),
              ),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: math.max(3, c.maxWidth * 0.08),
                    vertical: 2,
                  ),
                  child: Center(
                    child: Text(
                      title,
                      textAlign: TextAlign.center,
                      maxLines: compact ? 2 : 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: const Color(0xFF1F232B),
                        fontSize: titleSize,
                        fontWeight: FontWeight.w700,
                        height: 1.12,
                      ),
                    ),
                  ),
                ),
              ),
              if (!compact && c.maxHeight > 44)
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 3),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        badge,
                        style: TextStyle(
                          color: const Color(0xFF525866),
                          fontSize: metaSize,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (identity.serial != null || identity.region != null)
                        Flexible(
                          child: Text(
                            (identity.serial ?? identity.region ?? '')
                                .toUpperCase(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: const Color(0xFF64748B),
                              fontSize: metaSize,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// 2. Optical Discs (CD, PS1 Black CD, PS2 Blue CD, DVD, GC Mini-DVD, GD-ROM, BD)
// -----------------------------------------------------------------------------

class _OpticalDiscView extends StatelessWidget {
  const _OpticalDiscView({
    required this.identity,
    required this.title,
    required this.art,
    required this.compact,
    required this.spinTurns,
    this.fillSurface = false,
  });

  final PhysicalMediaIdentity identity;
  final String title;
  final ImageProvider? art;
  final bool compact;
  final double spinTurns;
  final bool fillSurface;

  @override
  Widget build(BuildContext context) {
    final scale = fillSurface
        ? 1.0
        : identity.mediumShape.discDiameterRatio.clamp(0.62, 1.0);
    return Center(
      child: FractionallySizedBox(
        widthFactor: scale,
        heightFactor: scale,
        child: Transform.rotate(
          angle: spinTurns * math.pi * 2,
          child: ClipPath(
            clipper: const _DiscRingClipper(),
            child: Stack(
              fit: StackFit.expand,
              children: [
                CustomPaint(
                  painter: _OpticalDiscBasePainter(
                    shape: identity.mediumShape,
                    kind: identity.mediumKind,
                  ),
                ),
                if (art != null)
                  Image(
                    image: art!,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                    filterQuality: FilterQuality.medium,
                    errorBuilder: (_, _, _) => _DiscGenericTypography(
                      identity: identity,
                      title: title,
                      compact: compact,
                    ),
                  )
                else
                  _DiscGenericTypography(
                    identity: identity,
                    title: title,
                    compact: compact,
                  ),
                CustomPaint(
                  painter: _OpticalDiscOverlayPainter(
                    shape: identity.mediumShape,
                    kind: identity.mediumKind,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DiscRingClipper extends CustomClipper<Path> {
  const _DiscRingClipper();

  @override
  Path getClip(Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final outer = math.min(size.width, size.height) / 2;
    final hole = outer * 0.135;
    return Path()
      ..fillType = PathFillType.evenOdd
      ..addOval(Rect.fromCircle(center: center, radius: outer))
      ..addOval(Rect.fromCircle(center: center, radius: hole));
  }

  @override
  bool shouldReclip(_DiscRingClipper old) => false;
}

class _OpticalDiscBasePainter extends CustomPainter {
  const _OpticalDiscBasePainter({
    required this.shape,
    required this.kind,
  });

  final MediumShapeSpec shape;
  final PhysicalMediumKind kind;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2;
    final rect = Rect.fromCircle(center: center, radius: radius);

    final base = shape.dataSurfaceColor;
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = SweepGradient(
          colors: [
            _lift(base, 0.16),
            base,
            _shade(base, 0.85),
            _lift(base, 0.22),
            base,
            _lift(base, 0.16),
          ],
        ).createShader(rect),
    );

    // Subtle console accent top band for unscraped generic discs.
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, 0, size.width, size.height * 0.34));
    canvas.drawCircle(
      center,
      radius,
      Paint()..color = shape.accentColor.withValues(alpha: 0.22),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OpticalDiscBasePainter old) =>
      old.shape != shape || old.kind != kind;
}

class _OpticalDiscOverlayPainter extends CustomPainter {
  const _OpticalDiscOverlayPainter({
    required this.shape,
    required this.kind,
  });

  final MediumShapeSpec shape;
  final PhysicalMediumKind kind;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2;

    // Dreamcast / Naomi GD-ROM signature dual-density ring separator.
    if (shape.dualRingGdRom) {
      canvas.drawCircle(
        center,
        radius * 0.56,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.2, radius * 0.03)
          ..color = Colors.black.withValues(alpha: 0.24),
      );
    }

    // Center clear clamping hub ring.
    canvas.drawCircle(
      center,
      radius * 0.31,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.0, radius * 0.055)
        ..color = Colors.white.withValues(alpha: 0.30),
    );
    canvas.drawCircle(
      center,
      radius * 0.17,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.8, radius * 0.035)
        ..color = Colors.black.withValues(alpha: 0.30),
    );

    // Subtle studio diagonal sheen across the disc print.
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Colors.white.withValues(alpha: 0.22),
            Colors.transparent,
            Colors.black.withValues(alpha: 0.14),
          ],
          stops: const [0.0, 0.48, 1.0],
        ).createShader(Rect.fromCircle(center: center, radius: radius)),
    );

    // Outer polycarbonate rim (PS1 obsidian black, PS2 CD cobalt blue, etc.).
    canvas.drawCircle(
      center,
      radius - math.max(1.0, radius * 0.02),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.8, radius * 0.045)
        ..color = shape.bodyColor.withValues(alpha: 0.92),
    );
  }

  @override
  bool shouldRepaint(_OpticalDiscOverlayPainter old) =>
      old.shape != shape || old.kind != kind;
}

class _DiscGenericTypography extends StatelessWidget {
  const _DiscGenericTypography({
    required this.identity,
    required this.title,
    required this.compact,
  });

  final PhysicalMediaIdentity identity;
  final String title;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final isDark = identity.mediumShape.dataSurfaceColor.computeLuminance() < 0.35;
    final ink = isDark ? const Color(0xFFF1F5F9) : const Color(0xFF1E293B);
    return LayoutBuilder(
      builder: (context, c) {
        final d = math.min(c.maxWidth, c.maxHeight);
        final titleSize = (d * 0.072).clamp(5.0, 15.0);
        final metaSize = (d * 0.052).clamp(4.0, 10.0);
        return Padding(
          padding: EdgeInsets.symmetric(horizontal: d * 0.15, vertical: d * 0.10),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                title,
                textAlign: TextAlign.center,
                maxLines: compact ? 1 : 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: ink,
                  fontSize: titleSize,
                  fontWeight: FontWeight.w800,
                  height: 1.1,
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    identity.mediumKind.shortBadge,
                    style: TextStyle(
                      color: identity.mediumShape.accentColor,
                      fontSize: metaSize,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.8,
                    ),
                  ),
                  if (!compact && (identity.serial != null || identity.region != null))
                    Text(
                      (identity.serial ?? identity.region ?? '').toUpperCase(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: ink.withValues(alpha: 0.68),
                        fontSize: metaSize * 0.88,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

// -----------------------------------------------------------------------------
// 3. PlayStation Portable UMD (60 mm disc inside translucent protective shell)
// -----------------------------------------------------------------------------

class _UmdShellView extends StatelessWidget {
  const _UmdShellView({
    required this.identity,
    required this.title,
    required this.art,
    required this.compact,
    required this.spinTurns,
  });

  final PhysicalMediaIdentity identity;
  final String title;
  final ImageProvider? art;
  final bool compact;
  final double spinTurns;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _UmdCasePainter(accent: identity.mediumShape.accentColor),
      child: Center(
        child: FractionallySizedBox(
          widthFactor: 0.80,
          heightFactor: 0.80,
          child: _OpticalDiscView(
            identity: identity,
            title: title,
            art: art,
            compact: compact,
            spinTurns: spinTurns,
          ),
        ),
      ),
    );
  }
}

class _UmdCasePainter extends CustomPainter {
  const _UmdCasePainter({required this.accent});
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final topR = w * 0.46;
    final bottomR = w * 0.14;
    final shell = Path()
      ..moveTo(bottomR, h)
      ..lineTo(w - bottomR, h)
      ..quadraticBezierTo(w, h, w, h - bottomR)
      ..lineTo(w, topR)
      ..arcToPoint(
        Offset(0, topR),
        radius: Radius.circular(w / 2),
        clockwise: false,
      )
      ..lineTo(0, h - bottomR)
      ..quadraticBezierTo(0, h, bottomR, h)
      ..close();

    canvas.drawPath(
      shell,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xF0F8FAFC), Color(0xDCE2E8F0)],
        ).createShader(Offset.zero & size),
    );
    canvas.drawPath(
      shell,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.2, w * 0.025)
        ..color = accent.withValues(alpha: 0.72),
    );
    // Silver UMD bottom shutter tab.
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(w * 0.34, h * 0.87, w * 0.32, h * 0.08),
        Radius.circular(w * 0.02),
      ),
      Paint()..color = const Color(0xFF94A3B8),
    );
  }

  @override
  bool shouldRepaint(_UmdCasePainter old) => old.accent != accent;
}

// -----------------------------------------------------------------------------
// 4. Magnetic Media (Floppy Disk, FDS Quick Disk, Cassette) & Arcade PCB
// -----------------------------------------------------------------------------

class _MagneticMediaView extends StatelessWidget {
  const _MagneticMediaView({
    required this.identity,
    required this.title,
    required this.art,
    required this.compact,
  });

  final PhysicalMediaIdentity identity;
  final String title;
  final ImageProvider? art;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final isFloppy = identity.mediumKind == PhysicalMediumKind.floppyDisk;
    final (l, t, w, h) = identity.mediumShape.labelRect;
    return CustomPaint(
      painter: _MagneticShellPainter(
        shape: identity.mediumShape,
        isFloppy: isFloppy,
      ),
      child: LayoutBuilder(
        builder: (context, c) => Stack(
          children: [
            Positioned(
              left: c.maxWidth * l,
              top: c.maxHeight * t,
              width: c.maxWidth * w,
              height: c.maxHeight * h,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: art != null
                    ? Image(
                        image: art!,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                        errorBuilder: (_, _, _) => _GenericLabel(
                          identity: identity,
                          title: title,
                          compact: compact,
                        ),
                      )
                    : _GenericLabel(
                        identity: identity,
                        title: title,
                        compact: compact,
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MagneticShellPainter extends CustomPainter {
  const _MagneticShellPainter({required this.shape, required this.isFloppy});

  final MediumShapeSpec shape;
  final bool isFloppy;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(size.width * 0.04)),
      Paint()..color = shape.bodyColor,
    );
    if (isFloppy) {
      // Metal sliding shutter.
      canvas.drawRect(
        Rect.fromLTWH(size.width * 0.28, 0, size.width * 0.44, size.height * 0.31),
        Paint()..color = const Color(0xFFB4BAC4),
      );
      canvas.drawRect(
        Rect.fromLTWH(size.width * 0.56, size.height * 0.05, size.width * 0.09, size.height * 0.21),
        Paint()..color = shape.bodyColor,
      );
    } else {
      // Cassette twin tape reel window.
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(size.width * 0.20, size.height * 0.65, size.width * 0.60, size.height * 0.22),
          Radius.circular(size.width * 0.03),
        ),
        Paint()..color = const Color(0xFF14161B),
      );
      final reel = Paint()..color = const Color(0xFFE2E8F0);
      canvas.drawCircle(Offset(size.width * 0.34, size.height * 0.76), size.height * 0.06, reel);
      canvas.drawCircle(Offset(size.width * 0.66, size.height * 0.76), size.height * 0.06, reel);
    }
  }

  @override
  bool shouldRepaint(_MagneticShellPainter old) =>
      old.shape != shape || old.isFloppy != isFloppy;
}

class _ArcadeBoardView extends StatelessWidget {
  const _ArcadeBoardView({
    required this.identity,
    required this.title,
    required this.art,
    required this.compact,
  });

  final PhysicalMediaIdentity identity;
  final String title;
  final ImageProvider? art;
  final bool compact;

  @override
  Widget build(BuildContext context) => _CartridgeOrCardView(
        identity: identity,
        title: title,
        art: art,
        compact: compact,
      );
}

// -----------------------------------------------------------------------------
// 5. Digital-Only Edition Module (eShop, PSN, XBLA, PICO-8, WiiWare…)
// -----------------------------------------------------------------------------

class _DigitalModuleView extends StatelessWidget {
  const _DigitalModuleView({
    required this.identity,
    required this.title,
    required this.art,
    required this.compact,
  });

  final PhysicalMediaIdentity identity;
  final String title;
  final ImageProvider? art;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final accent = identity.mediumShape.accentColor;
    final body = identity.mediumShape.bodyColor;
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(compact ? 8 : 18),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [_lift(body, 0.14), body, _shade(body, 0.7)],
        ),
        border: Border.all(
          color: accent.withValues(alpha: 0.75),
          width: compact ? 1.2 : 2.0,
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(compact ? 7 : 16),
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (art != null)
              Opacity(
                opacity: 0.88,
                child: Image(
                  image: art!,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            if (art == null)
              LayoutBuilder(
                builder: (context, c) {
                  final unit = math.min(c.maxWidth, c.maxHeight);
                  return Padding(
                    padding: EdgeInsets.all(unit * 0.12),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.memory_rounded,
                          size: (unit * 0.28).clamp(12.0, 42.0),
                          color: accent,
                        ),
                        SizedBox(height: unit * 0.06),
                        Text(
                          title,
                          textAlign: TextAlign.center,
                          maxLines: compact ? 1 : 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: (unit * 0.11).clamp(5.5, 14.0),
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (!compact) ...[
                          SizedBox(height: unit * 0.04),
                          Text(
                            'DIGITAL',
                            style: TextStyle(
                              color: accent,
                              fontSize: (unit * 0.08).clamp(5.0, 10.0),
                              fontWeight: FontWeight.w800,
                              letterSpacing: 1.2,
                            ),
                          ),
                        ],
                      ],
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}

Color _lift(Color c, double k) => Color.lerp(c, const Color(0xFFFFFFFF), k)!;

Color _shade(Color c, double k) => Color.from(
      alpha: c.a,
      red: (c.r * k).clamp(0.0, 1.0),
      green: (c.g * k).clamp(0.0, 1.0),
      blue: (c.b * k).clamp(0.0, 1.0),
    );

Color _contrastInk(Color bg) =>
    bg.computeLuminance() > 0.45 ? const Color(0xFF14171F) : Colors.white;
