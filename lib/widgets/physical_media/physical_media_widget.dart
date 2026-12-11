import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:neostation/l10n/physical_media_locale.dart';
import 'package:neostation/services/physical_media/physical_media_catalog.dart';
import 'package:neostation/services/physical_media/physical_media_resolver.dart';

/// Renders a game's original physical medium (cartridge, game card, CD, DVD,
/// GameCube mini-DVD, Dreamcast GD-ROM, Blu-ray, PSP UMD…) from its scraped
/// ScreenScraper `support-2D` scan (or preserved manual user image).
///
/// No generic procedural cartridge/disc/UMD shape is drawn: when the support
/// image has not been scraped yet, a clean neutral card is displayed instead.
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
  /// [AspectRatio] wrapper (the 3D [GameBoxModel] face already carries the
  /// exact millimeter size).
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
    final art = _artProvider();
    final placeholder = _UnscrapedPhysicalMediaPlaceholder(
      identity: identity,
      title: title,
      compact: compact,
      fillSurface: fillSurface,
    );

    if (art != null) {
      Widget scanned = Image(
        image: art,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, _, _) => placeholder,
      );
      if (spinTurns != 0.0) {
        scanned = Transform.rotate(
          angle: spinTurns * math.pi * 2,
          child: scanned,
        );
      }
      if (fillSurface) {
        return RepaintBoundary(
          child: SizedBox.expand(child: scanned),
        );
      }
      return RepaintBoundary(child: scanned);
    }

    if (fillSurface) {
      return RepaintBoundary(child: placeholder);
    }

    return RepaintBoundary(
      child: AspectRatio(
        aspectRatio: 1.0,
        child: placeholder,
      ),
    );
  }
}

/// Library card presenting a game on its scraped ScreenScraper physical medium
/// with an edition badge and optional provenance/credits sheet trigger.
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

/// Clean neutral placeholder shown when ScreenScraper `support-2D` has not
/// been scraped yet (never draws a fake procedural cartridge, disc or UMD).
class _UnscrapedPhysicalMediaPlaceholder extends StatelessWidget {
  const _UnscrapedPhysicalMediaPlaceholder({
    required this.identity,
    required this.title,
    required this.compact,
    required this.fillSurface,
  });

  final PhysicalMediaIdentity identity;
  final String title;
  final bool compact;
  final bool fillSurface;

  IconData _iconFor(PhysicalMediumKind kind) => switch (kind) {
        PhysicalMediumKind.cd ||
        PhysicalMediumKind.dvd ||
        PhysicalMediumKind.miniDvd ||
        PhysicalMediumKind.gdRom ||
        PhysicalMediumKind.bluRay ||
        PhysicalMediumKind.umd =>
          Icons.album_outlined,
        PhysicalMediumKind.cartridge ||
        PhysicalMediumKind.gameCard ||
        PhysicalMediumKind.huCard ||
        PhysicalMediumKind.arcadeBoard =>
          Icons.memory_rounded,
        PhysicalMediumKind.floppyDisk || PhysicalMediumKind.cassette =>
          Icons.save_outlined,
        PhysicalMediumKind.digital => Icons.cloud_done_outlined,
      };

  @override
  Widget build(BuildContext context) {
    final accent = identity.consoleProfile.consoleAccentColor;
    final radius = fillSurface ? 6.0 : (compact ? 10.0 : 14.0);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xFF141821).withValues(alpha: 0.88),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(
          color: accent.withValues(alpha: 0.34),
          width: 1,
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final minSide = math.min(
            constraints.maxWidth.isFinite ? constraints.maxWidth : 120.0,
            constraints.maxHeight.isFinite ? constraints.maxHeight : 120.0,
          );
          final verySmall = compact || minSide < 84;
          return Padding(
            padding: EdgeInsets.all(verySmall ? 6 : 12),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  _iconFor(identity.mediumKind),
                  size: (minSide * (verySmall ? 0.36 : 0.24)).clamp(16.0, 40.0),
                  color: accent.withValues(alpha: 0.85),
                ),
                if (!verySmall) ...[
                  const SizedBox(height: 8),
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.90),
                      fontSize: (minSide * 0.085).clamp(10.0, 14.0),
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    PhysicalMediaLocale.text(
                      context,
                      PhysicalMediaLocale.notScrapedBadge,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.55),
                      fontSize: (minSide * 0.068).clamp(8.5, 11.0),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}
