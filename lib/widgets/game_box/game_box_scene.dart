import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:neostation/services/game_box/game_box_art_fit.dart';
import 'package:neostation/services/game_box/game_box_profile.dart';
import 'package:neostation/services/physical_media/physical_media_resolver.dart';
import 'package:neostation/widgets/game_box/game_box_geometry.dart';
import 'package:neostation/widgets/game_box/game_box_spine_design.dart';
import 'package:neostation/widgets/game_box/game_box_surfaces.dart';
import 'package:neostation/widgets/physical_media/physical_media_widget.dart';

/// Images and texts shown on a box.
///
/// Providers are owned by the caller (sizes for browsing or inspection, cache
/// eviction). A null provider means the scan is not available: the scene then
/// draws a neutral surface instead, never another face's scan.
///
/// A face image is placed by what it is ([frontNature], [backNature]) and by
/// its proportions ([frontAspect], [backAspect]): a flat scan fills the
/// printed area of the case without being distorted (docs/game-box-3d.md
/// § 13), a window of a full cover sheet shows only its own part, and
/// catalogue art (logo, icon, 3D render) is shown small on a neutral cover.
class GameBoxArt {
  const GameBoxArt({
    required this.title,
    this.front,
    this.back,
    this.spine,
    this.support,
    this.spineLandscape = false,
    this.backAspect,
    this.edgeColor,
    this.frontFallback,
    this.backUnavailable = '',
    this.gloss = true,
    this.glossStrength = 1,
    this.bookletCover,
    this.compact = false,
    this.frontAspect,
    this.frontNature = GameBoxArtNature.scan,
    this.frontWindow = GameBoxArtLayout.full,
    this.backNature = GameBoxArtNature.scan,
    this.backWindow = GameBoxArtLayout.full,
    this.spineWindow = GameBoxArtLayout.full,
    this.frontBand,
    this.backBand,
    this.composedBack,
    this.composedBackLabel = '',
    this.spineAspect,
    this.spineFit = GameBoxSpineFit.trimFold,
    this.gameLogo,
    this.physicalMedia,
    this.supportCrop,
  });

  final String title;

  /// The game's resolved original physical medium (cartridge, game card, CD,
  /// DVD, GameCube mini-DVD, Dreamcast GD-ROM, PSP UMD, Blu-ray, etc.).
  final PhysicalMediaIdentity? physicalMedia;

  /// Non-destructive tight opaque bounding box (in `0..1` fractions) of the
  /// scraped `support-2D` scan, removing transparent margin double borders.
  final Rect? supportCrop;

  /// The game's own logo (the scraped "wheel"), printed on a spine drawn
  /// from its platform's template when that template takes it (§ 27).
  final ImageProvider? gameLogo;
  final ImageProvider? front;
  final ImageProvider? back;
  final ImageProvider? spine;
  final ImageProvider? support;

  /// Width / height of the front image file (null: unknown, filled as is).
  final double? frontAspect;

  /// What the front and back images are (a scan, a cover sheet, catalogue
  /// art…).
  final GameBoxArtNature frontNature;
  final GameBoxArtNature backNature;

  /// Part of the front, back or spine image that is this face (a window of
  /// a full cover sheet; the whole image otherwise).
  final Rect frontWindow;
  final Rect backWindow;
  final Rect spineWindow;

  /// Colour of the neutral bands left around a print whose proportions
  /// differ from the printed area (sampled from the image's border).
  final Color? frontBand;
  final Color? backBand;

  /// 0..1: fades the sleeve reflection continuously (zoom, back turned).
  final double glossStrength;

  /// The spine scan is stored lying down (text left to right): it is turned a
  /// quarter clockwise to run along the spine.
  final bool spineLandscape;

  /// Width / height of the back scan. A jewel-case back inlay scanned with
  /// its two folding spines is wider (≈ 151 × 118 mm) than the visible back
  /// (≈ 138 × 118 mm): the spines are then shown on the sides of the case.
  final double? backAspect;

  /// Colour of the top, bottom and edges of a cardboard box, sampled from the
  /// front scan's border when known.
  final Color? edgeColor;

  /// Shown on the front when there is no front scan (NeoStation's usual
  /// replacement card).
  final Widget? frontFallback;

  /// Discreet notice on a neutral back ("Back not available").
  final String backUnavailable;

  /// Width / height of the spine strip cut from a full cover sheet, when
  /// known: it is drawn with its own proportions (§ 23).
  final double? spineAspect;

  /// How that strip sits on the spine.
  final GameBoxSpineFit spineFit;

  /// Verified details for a reconstructed back, shown when no authentic back
  /// can be drawn (docs/game-box-3d.md § 21); null keeps the neutral back.
  final GameBoxBackDetails? composedBack;

  /// « Verso reconstitué » in the player's language.
  final String composedBackLabel;

  /// Faint reflection of the clear plastic sleeve. The inspector turns it
  /// off while the back is read or zoomed, so that it never covers print.
  final bool gloss;

  /// First page of the game's PDF manual, drawn on the booklet in the box.
  final ui.Image? bookletCover;

  /// Small boxes of the grid and list: the corner facets, sleeve reflection
  /// and clear-plastic rims are left out (they are below a pixel there).
  final bool compact;

  /// Fraction of a jewel back inlay taken by each folding spine.
  static const jewelSpineFraction = 6.5 / 151;

  bool get backHasJewelSpines => (backAspect ?? 0) >= 1.22;

  GameBoxArt copyWith({
    bool? gloss,
    ui.Image? bookletCover,
    ImageProvider? back,
    ImageProvider? front,
    Rect? backWindow,
    Rect? frontWindow,
    PhysicalMediaIdentity? physicalMedia,
    Rect? supportCrop,
  }) =>
      GameBoxArt(
        title: title,
        front: front ?? this.front,
        back: back ?? this.back,
        spine: spine,
        support: support,
        spineLandscape: spineLandscape,
        backAspect: backAspect,
        edgeColor: edgeColor,
        frontFallback: frontFallback,
        backUnavailable: backUnavailable,
        gloss: gloss ?? this.gloss,
        glossStrength: glossStrength,
        bookletCover: bookletCover ?? this.bookletCover,
        compact: compact,
        frontAspect: frontAspect,
        frontNature: frontNature,
        frontWindow: frontWindow ?? this.frontWindow,
        backNature: backNature,
        backWindow: backWindow ?? this.backWindow,
        spineWindow: spineWindow,
        frontBand: frontBand,
        backBand: backBand,
        composedBack: composedBack,
        composedBackLabel: composedBackLabel,
        spineAspect: spineAspect,
        spineFit: spineFit,
        gameLogo: gameLogo,
        physicalMedia: physicalMedia ?? this.physicalMedia,
        supportCrop: supportCrop ?? this.supportCrop,
      );

  /// Proportions of the part of the front image that is the front.
  double? get frontPartAspect => _part(frontAspect, frontWindow);

  /// Proportions of the part of the back image that is the back.
  double? get backPartAspect => _part(backAspect, backWindow);

  static double? _part(double? aspect, Rect window) {
    if (aspect == null || !aspect.isFinite || aspect <= 0) return null;
    if (window.height <= 0) return null;
    return aspect * window.width / window.height;
  }
}

/// Paints a [GameBoxModel] at a [BoxPose], optionally open.
class GameBoxScene extends StatelessWidget {
  const GameBoxScene({
    super.key,
    required this.model,
    required this.art,
    this.pose = BoxPose.rest,
    this.opening = BoxOpening.closed,
    this.rotationSafeFit = true,
    this.fitPadding = 0.86,
    this.outlineBlend = 0,
    this.groundShadow = false,
  });

  final GameBoxModel model;
  final GameBoxArt art;
  final BoxPose pose;
  final BoxOpening opening;
  final bool rotationSafeFit;
  final double fitPadding;

  /// See [BoxProjector.outlineBlend].
  final double outlineBlend;

  /// Soft shadow under the box (inspector), drawn behind it.
  final bool groundShadow;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final size = constraints.biggest;
      if (!size.isFinite || size.isEmpty) return const SizedBox.shrink();
      final projector = BoxProjector(
        model: model,
        viewport: size,
        pose: pose,
        opening: opening,
        rotationSafeFit: rotationSafeFit,
        fitPadding: fitPadding,
        outlineBlend: outlineBlend,
      );
      final faces = projector.project();
      return SizedBox.fromSize(
        size: size,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            if (groundShadow) _shadow(projector, size),
            for (final (i, f) in faces.indexed) ...[
              // The box steps back behind the support held up to the camera
              // (docs/game-box-3d.md § 30).
              if (opening.supportTake > 0 && f.part.id == 'support' && (i == 0 || faces[i - 1].part.id != 'support'))
                Positioned.fill(
                  key: const ValueKey('game_box_support_scrim'),
                  child: IgnorePointer(
                    child: ColoredBox(color: Color.fromRGBO(6, 7, 10, 0.6 * _eased(opening.supportTake))),
                  ),
                ),
              Positioned(
                left: 0,
                top: 0,
                child: Transform(
                  key: ValueKey(f.face.id),
                  transform: f.matrix,
                  child: SizedBox(
                    width: f.width,
                    height: f.height,
                    child: _lit(f, _surface(f)),
                  ),
                ),
              ),
            ],
          ],
        ),
      );
    });
  }

  static double _eased(double t) {
    final c = t.clamp(0.0, 1.0);
    return c * c * (3 - 2 * c);
  }

  Widget _shadow(BoxProjector projector, Size size) {
    final s = projector.scale * pose.zoom;
    final w = model.width * s * 1.15;
    final cx = size.width / 2 + pose.panX + projector.offsetX;
    final cy = size.height / 2 + pose.panY + projector.offsetY + model.height * s * 0.5;
    return Positioned(
      left: cx - w / 2,
      top: cy - w * 0.06,
      width: w,
      height: w * 0.16,
      child: const IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              colors: [Color(0x55000000), Color(0x00000000)],
            ),
          ),
        ),
      ),
    );
  }

  /// [child] under the light of its face (docs/game-box-3d.md § 20).
  Widget _lit(ProjectedFace f, Widget child) {
    final light = lightOf(f);
    final Widget lit = light.isEmpty
        ? child
        : Stack(fit: StackFit.expand, children: [
            child,
            IgnorePointer(child: CustomPaint(painter: light)),
          ]);
    // The light stays on the face's own outline: exact SupportSilhouette
    // (including optical center spindle hole, PSP UMD D-shell, 3DS lock tab,
    // Game Boy notch, GBA flared lip, arches, NES neck) for supports, or
    // rounded corners for cases (docs/game-box-3d.md § 30 & § 31).
    final surface = f.face.surface;
    final flatSupport = surface == BoxSurface.supportFront || surface == BoxSurface.supportBack;
    if (flatSupport) {
      final silhouette = model.supportSilhouette;
      if (silhouette != null) {
        return ClipPath(
          clipper: _SilhouetteClipper(
            silhouette,
            mirroredX: surface == BoxSurface.supportBack,
          ),
          child: lit,
        );
      }
      if (!light.isEmpty && (model.fittedSupportSize?.$4 ?? false)) return ClipOval(child: lit);
    }
    final r = f.face.cornerRadius * f.pxPerMm;
    if (r > 0.5) return ClipRRect(borderRadius: BorderRadius.circular(r), child: lit);
    return lit;
  }

  /// Light on [f]: the shade of its orientation, then, on the outside of
  /// the box, what its material does with the light. A side of dark plastic
  /// is darkened less and catches a sheen, so it never melts into a dark
  /// background; gloss grows at grazing angles; every fold or rounded edge
  /// between two sides catches a thin line of light, so the top, the
  /// bottom, the spine and the opening side read as solid panels while the
  /// box turns. A face seen straight on keeps its print untouched.
  @visibleForTesting
  GameBoxFaceLight lightOf(ProjectedFace f) {
    final surface = f.face.surface;
    double darkenOf(double shade) => (1 - shade).clamp(0.0, 0.5).toDouble();
    final darkenBase = darkenOf(f.shade);
    // A facet of a curved surface is lit from one border to the other
    // (§ 29): its neighbours meet it without a step.
    final curved = f.shadeStart != null && f.shadeEnd != null;
    final darkenStart = curved ? darkenOf(f.shadeStart!) : darkenBase;
    final darkenEnd = curved ? darkenOf(f.shadeEnd!) : null;
    if (surface == BoxSurface.supportEdge) {
      final tone = _supportEdgeColor;
      final dark = ((0.3 - tone.computeLuminance()) / 0.3).clamp(0.0, 1.0).toDouble();
      final oblique = (1 - f.facing).clamp(0.0, 1.0).toDouble();
      final scale = art.compact ? 0.6 : 1.0;
      return GameBoxFaceLight(
        darken: darkenStart * (1 - 0.45 * dark),
        darkenEnd: darkenEnd == null ? null : darkenEnd * (1 - 0.45 * dark),
        sheen: (0.03 + 0.085 * oblique) + 0.08 * dark,
        rim: (0.16 + 0.14 * dark) * scale,
        rimWidth: (f.pxPerMm * 0.35).clamp(0.6, 1.8).toDouble(),
        rimVertical: false,
        rimHorizontal: true,
      );
    }
    if (surface == BoxSurface.supportFront || surface == BoxSurface.supportBack) {
      final oblique = (1 - f.facing).clamp(0.0, 1.0).toDouble();
      if (f.facing > 0.995) {
        return GameBoxFaceLight(darken: darkenStart * 0.85, darkenEnd: darkenEnd);
      }
      return GameBoxFaceLight(
        darken: darkenStart * 0.85,
        darkenEnd: darkenEnd == null ? null : darkenEnd * 0.85,
        sheen: 0.065 * oblique,
      );
    }
    if (!_outside(surface)) return GameBoxFaceLight(darken: darkenStart, darkenEnd: darkenEnd);
    final side = surface != BoxSurface.front && surface != BoxSurface.back;
    final tone = _materialTone(f);
    final dark = tone == null ? 0.0 : ((0.3 - tone.computeLuminance()) / 0.3).clamp(0.0, 1.0).toDouble();
    final oblique = (1 - f.facing).clamp(0.0, 1.0).toDouble();
    final glossy = !_cardboard;
    final scale = art.compact ? 0.6 : 1.0;
    final double sheen, rim;
    if (side) {
      sheen = (glossy ? 0.025 + 0.08 * oblique : 0.01 + 0.035 * oblique) + 0.085 * dark;
      rim = ((glossy ? 0.24 : 0.17) + 0.16 * dark) * scale;
    } else {
      sheen = 0;
      // The plastic around the print of a dark case keeps a faint outline.
      final caseDark = _cardboard || _clear
          ? 0.0
          : ((0.3 - _profile.caseColor.computeLuminance()) / 0.3).clamp(0.0, 1.0).toDouble();
      rim = (0.26 * oblique + 0.08 * caseDark) * scale;
    }
    // Which borders meet another side: across the depth always, the others
    // only on a box with sharp corners (rounded corners carry their own).
    final depthAlongU = f.face.u.z.abs() > 0.9;
    final depthAlongV = f.face.v.z.abs() > 0.9;
    final sharp = _profile.cornerRadius <= 0.01;
    return GameBoxFaceLight(
      darken: darkenStart * (1 - 0.55 * dark),
      darkenEnd: darkenEnd == null ? null : darkenEnd * (1 - 0.55 * dark),
      sheen: sheen,
      rim: rim,
      rimWidth: (f.pxPerMm * 0.45).clamp(0.7, 2.2).toDouble(),
      rimVertical: !side || sharp || depthAlongU,
      rimHorizontal: !side || sharp || depthAlongV,
      radius: side ? 0 : f.face.cornerRadius * f.pxPerMm,
    );
  }

  /// Faces on the outside of a closed box.
  static bool _outside(BoxSurface s) =>
      s == BoxSurface.front ||
      s == BoxSurface.back ||
      s == BoxSurface.spine ||
      s == BoxSurface.spineRight ||
      s == BoxSurface.top ||
      s == BoxSurface.bottom ||
      s == BoxSurface.edge;

  /// Colour of the material a side shows, or null when it shows a print.
  Color? _materialTone(ProjectedFace f) {
    switch (f.face.surface) {
      case BoxSurface.top:
      case BoxSurface.bottom:
      case BoxSurface.edge:
        if (_jewel) return _clearEdgeColor;
        if (_cardboard) return art.spine == null ? _design.background : null;
        return _clear ? _clearPlastic : _edge;
      case BoxSurface.spine:
        if (_jewel) return _tray;
        return art.spine == null ? _design.background : null;
      case BoxSurface.spineRight:
        return _tray;
      default:
        return null;
    }
  }

  GameBoxProfile get _profile => model.profile;
  bool get _jewel => _profile.caseKind == GameBoxCaseKind.jewelCase;
  bool get _cardboard => _profile.caseKind == GameBoxCaseKind.cardboard;
  bool get _plasticCase =>
      _profile.caseKind == GameBoxCaseKind.keepCase || _profile.caseKind == GameBoxCaseKind.clamshell;

  /// Clear plastic case: the printed cover is seen through the sleeve, the
  /// plastic only adds a faint rim and reflection.
  bool get _clear => _plasticCase && _profile.isClear;

  Color get _edge => _cardboard ? (art.edgeColor ?? _profile.caseColor) : _profile.caseColor;

  /// Neutral print of a missing spine: the platform's cover tone under a
  /// clear case, the plastic colour otherwise.
  Color get _neutralSpine => _clear ? _profile.resolvedInsertColor : _edge;

  /// The platform's spine, for the sides no scan shows (§ 27). Templates of
  /// game cases are their own; other boxes take the colour of their print.
  GameBoxSpineDesign get _design => GameBoxSpineDesign.of(_profile, print: art.edgeColor);

  /// A spine drawn from [_design], [heightMm] long.
  Widget _designedSpine(double heightMm) => GameBoxDesignedSpine(
        design: _design,
        title: art.title,
        gameLogo: art.compact ? null : art.gameLogo,
        heightMm: heightMm,
        compact: art.compact,
      );

  /// The spine standing (top at the top): its scan, else its template.
  Widget _standingSpine() => art.spine != null ? _spineImage(art.spine!) : _designedSpine(_profile.height);

  /// A missing or rejected back: plain, clearly not a print.
  static const Color _neutralBack = Color(0xFF2B2D33);

  /// Tray seen through a jewel case's clear plastic.
  Color get _tray => _profile.resolvedInteriorColor;

  Widget _surface(ProjectedFace f) {
    final mm = f.pxPerMm;
    switch (f.face.surface) {
      case BoxSurface.front:
        return _front(f, mm);
      case BoxSurface.back:
        return _back(f, mm);
      case BoxSurface.spine:
        return _spineLeft(f, mm);
      case BoxSurface.spineRight:
        return _spineRight(f, mm);
      case BoxSurface.top:
      case BoxSurface.bottom:
        if (_jewel) return _clearEdge(mm);
        if (_cardboard) {
          // The title flap shows the spine lying along it, as on a real box;
          // the bottom flap keeps the print's colour and the platform mark.
          return GameBoxCardboardFlap(
            design: _design,
            spine: _standingSpine(),
            spineAspect: _profile.height > 0 ? _profile.depth / _profile.height : 0.15,
            top: f.face.surface == BoxSurface.top,
            compact: art.compact,
          );
        }
        return _plasticEdge(seam: _plasticCase, mm: mm);
      case BoxSurface.edge:
        if (_jewel) return _clearEdge(mm);
        if (_cardboard && f.face.id.endsWith('.right')) {
          // A cardboard box prints its spine on both long sides: the spine
          // scan (or its template) shows here too.
          return _standingSpine();
        }
        // Grip ridges are moulded in the opaque DVD-family cases only.
        final ridged = _plasticCase && !_clear && f.face.id.endsWith('.right') && f.face.width > 6;
        return _plasticEdge(ridged: ridged, mm: mm);
      case BoxSurface.interior:
        final media = _resolvedPhysicalMedia;
        return CustomPaint(
          painter: GameBoxInteriorPainter(
            kind: _profile.caseKind,
            color: _profile.resolvedInteriorColor,
            hub: media != null ? media.mediumKind.isOpticalOrUmd : _profile.disc != null,
            teeth: media != null
                ? media.mediumKind.isOpticalDisc
                : (_profile.disc != null && !(_profile.disc!.shell)),
            cardSlot: media != null
                ? media.mediumKind == PhysicalMediumKind.gameCard
                : _profile.support == GameBoxSupportKind.card,
            contourKind: model.supportSilhouette?.contourKind,
          ),
        );
      case BoxSurface.lidInner:
        return CustomPaint(
          painter: GameBoxLidInnerPainter(
            kind: _profile.caseKind,
            color: _profile.resolvedInteriorColor,
          ),
        );
      case BoxSurface.supportFront:
        return _supportFront(f);
      case BoxSurface.bookletCover:
        return GameBoxBookletCover(title: art.title, page: art.bookletCover);
      case BoxSurface.bookletBack:
        return const CustomPaint(painter: GameBoxBookletPaperPainter());
      case BoxSurface.bookletPages:
        return const CustomPaint(painter: GameBoxBookletPaperPainter(pages: true));
      case BoxSurface.bookletSpine:
        return const CustomPaint(painter: GameBoxBookletPaperPainter(spine: true));
      case BoxSurface.supportBack:
        return _supportBack(f);
      case BoxSurface.supportEdge:
        return CustomPaint(
          painter: GameBoxSupportEdgePainter(
            role: f.face.edgeRole ?? SupportEdgeRole.side,
            contourKind: model.supportSilhouette?.contourKind ?? SupportContourKind.rectCart,
            bodyColor: _supportEdgeColor,
            dataSurfaceColor: _resolvedPhysicalMedia?.mediumShape.dataSurfaceColor,
            pxPerMm: mm,
          ),
        );
    }
  }

  // Front ---------------------------------------------------------------------

  Widget _front(ProjectedFace f, double mm) {
    final front = art.front;
    if (_jewel) {
      return _jewelFront(f, mm, front);
    }
    final Widget picture;
    if (front == null) {
      picture = art.frontFallback ??
          GameBoxNeutralFace(color: _clear ? _neutralBack : _profile.caseColor, notice: art.title);
    } else if (art.frontNature == GameBoxArtNature.promo || art.frontNature == GameBoxArtNature.render3d) {
      // Catalogue art is never the print of a case: a neutral cover shows it
      // small and whole, with the title in plain type.
      picture = GameBoxNeutralCover(
        art: _crop(front, art.frontWindow),
        artAspect: art.frontPartAspect,
        title: art.title,
        color: _clear ? _neutralBack : _profile.caseColor,
        compact: art.compact,
      );
    } else if (_cardboard) {
      // The box follows its art's proportions.
      picture = _crop(front, art.frontWindow);
    } else {
      picture = _printed(front, art.frontWindow, art.frontPartAspect, art.frontBand);
    }
    if (_cardboard) return picture;
    return _sleeved(picture, mm, gloss: art.gloss && !art.compact);
  }

  /// A printed cover under the sleeve of a plastic case: inside a thin rim of
  /// coloured plastic, or seen through clear plastic up to the case's edge.
  Widget _sleeved(Widget picture, double mm, {required bool gloss}) {
    final rim = _profile.printInset * mm;
    final rimY = _profile.printInsetY * mm;
    final strength = art.glossStrength.clamp(0.0, 1.0).toDouble();
    if (_clear) {
      return Stack(fit: StackFit.expand, children: [
        ColoredBox(color: _profile.resolvedInteriorColor),
        Padding(padding: EdgeInsets.symmetric(horizontal: rim * 0.45, vertical: rimY * 0.45), child: picture),
        if (!art.compact) _ClearSleeve(rim: rim),
        if (gloss && strength > 0.01) _SleeveGloss(strength: strength),
      ]);
    }
    return Stack(fit: StackFit.expand, children: [
      ColoredBox(color: _profile.caseColor),
      Padding(padding: EdgeInsets.symmetric(horizontal: rim, vertical: rimY), child: picture),
      if (gloss && strength > 0.01) _SleeveGloss(strength: strength),
    ]);
  }

  /// [provider]'s [window] placed on the printed area without distortion
  /// (docs/game-box-3d.md § 13): close proportions fill it, scan margins are
  /// trimmed, any remaining difference leaves neutral bands.
  Widget _printed(ImageProvider provider, Rect window, double? aspect, Color? band) {
    return LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth, h = c.maxHeight;
      if (aspect == null || !w.isFinite || !h.isFinite || w <= 0 || h <= 0) {
        return _crop(provider, window);
      }
      final layout = GameBoxArtFit.fit(aspect, w / h);
      final source = Rect.fromLTWH(
        window.left + layout.source.left * window.width,
        window.top + layout.source.top * window.height,
        layout.source.width * window.width,
        layout.source.height * window.height,
      );
      if (layout.target == GameBoxArtLayout.full) return _crop(provider, source);
      final t = layout.target;
      return Stack(children: [
        Positioned.fill(child: ColoredBox(color: band ?? _neutralBack)),
        Positioned(
          left: t.left * w,
          top: t.top * h,
          width: t.width * w,
          height: t.height * h,
          child: _crop(provider, source),
        ),
      ]);
    });
  }

  /// The lid of a jewel case: clear plastic over the black tray, the hinge
  /// band on the left, the square booklet on the right of it.
  Widget _jewelFront(ProjectedFace f, double mm, ImageProvider? front) {
    final hinge = GameBoxProfile.jewelHinge * mm;
    return Stack(fit: StackFit.expand, children: [
      ColoredBox(color: _tray),
      Positioned(
        left: hinge + 1.5 * mm,
        right: 2.5 * mm,
        top: 2.5 * mm,
        bottom: 2.5 * mm,
        child: front == null
            ? (art.frontFallback ?? GameBoxNeutralFace(color: _profile.caseColor, notice: art.title))
            : _image(front, BoxFit.contain),
      ),
      Positioned(
        left: 0,
        top: 0,
        bottom: 0,
        width: hinge,
        child: const CustomPaint(painter: GameBoxJewelHingePainter()),
      ),
      if (art.gloss && !art.compact) const _SleeveGloss(strength: 1.25),
      if (!art.compact) const _ClearRim(),
    ]);
  }

  // Back ----------------------------------------------------------------------

  Widget _back(ProjectedFace f, double mm) {
    final back = art.back;
    if (back == null ||
        art.backNature == GameBoxArtNature.promo ||
        art.backNature == GameBoxArtNature.render3d) {
      final details = art.composedBack;
      if (details != null) return _composedBack(details, mm);
      return GameBoxNeutralFace(
        color: _jewel ? _tray : (_clear ? _neutralBack : _edge),
        notice: art.backUnavailable.isEmpty ? null : art.backUnavailable,
        icon: Icons.image_not_supported_outlined,
      );
    }
    if (_jewel) {
      // The back inlay, seen through the clear bottom of the tray. A scan
      // that includes the folding spines shows only its middle here.
      final strip = art.backHasJewelSpines ? GameBoxArt.jewelSpineFraction : 0.0;
      return Stack(fit: StackFit.expand, children: [
        ColoredBox(color: _tray),
        Padding(
          padding: EdgeInsets.symmetric(horizontal: 2 * mm, vertical: 3.5 * mm),
          child: _crop(back, Rect.fromLTRB(strip, 0, 1 - strip, 1)),
        ),
        if (!art.compact) const _ClearRim(),
      ]);
    }
    final printed = _printed(back, art.backWindow, art.backPartAspect, art.backBand);
    if (_cardboard) return printed;
    return _sleeved(printed, mm, gloss: false);
  }

  /// No authentic back: one composed from the game's verified details,
  /// labelled as a reconstruction (docs/game-box-3d.md § 21), printed where a
  /// back would be.
  Widget _composedBack(GameBoxBackDetails details, double mm) {
    final composed = GameBoxComposedBack(
      color: art.edgeColor ?? _profile.resolvedInsertColor,
      details: details,
      label: art.composedBackLabel,
      compact: art.compact,
    );
    if (_jewel) {
      return Stack(fit: StackFit.expand, children: [
        ColoredBox(color: _tray),
        Padding(padding: EdgeInsets.symmetric(horizontal: 2 * mm, vertical: 3.5 * mm), child: composed),
        if (!art.compact) const _ClearRim(),
      ]);
    }
    if (_cardboard) return composed;
    return _sleeved(composed, mm, gloss: false);
  }

  // Spines --------------------------------------------------------------------

  /// The spine image laid out at the face's full (uncut) size, then windowed.
  Widget _spineLeft(ProjectedFace f, double mm) {
    final spine = art.spine;
    if (_jewel) {
      // Hinge side: the spine of the back inlay behind clear plastic, with the
      // lid's hinge knuckles at both ends.
      Widget? strip;
      if (spine != null) {
        strip = _spineImage(spine);
      } else if (art.back != null && art.backHasJewelSpines) {
        // Right-hand strip of the inlay, as scanned flat, folds onto the hinge
        // side unchanged.
        strip = _crop(art.back!, const Rect.fromLTRB(1 - GameBoxArt.jewelSpineFraction, 0, 1, 1));
      }
      return _jewelSide(mm, strip ?? _designedSpine(_profile.height), hinge: true);
    }
    final Widget full = spine == null ? _designedSpine(_profile.height) : _spineImage(spine);
    final Widget printed;
    if (_clear) {
      // The spine of the cover seen through the clear plastic, with the
      // two bright edges of the panels.
      printed = Stack(fit: StackFit.expand, children: [
        full,
        if (!art.compact) _ClearSpineEdges(mm: mm),
      ]);
    } else if (_plasticCase) {
      printed = Stack(fit: StackFit.expand, children: [
        ColoredBox(color: _profile.caseColor),
        // The spine of the cover, under the sleeve, between the plastic of
        // the front and back panels.
        Padding(padding: EdgeInsets.symmetric(horizontal: 0.9 * mm), child: full),
      ]);
    } else {
      printed = full;
    }
    return _window(printed, f.face.source, f.width, f.height);
  }

  Widget _spineRight(ProjectedFace f, double mm) {
    Widget? strip;
    if (art.back != null && art.backHasJewelSpines) {
      strip = _crop(art.back!, const Rect.fromLTRB(0, 0, GameBoxArt.jewelSpineFraction, 1));
    }
    if (strip == null) return _clearEdge(mm);
    return _jewelSide(mm, strip, hinge: false);
  }

  Widget _jewelSide(double mm, Widget strip, {required bool hinge}) {
    return Stack(fit: StackFit.expand, children: [
      ColoredBox(color: _tray),
      Padding(
        padding: EdgeInsets.symmetric(horizontal: 1.6 * mm, vertical: 3.5 * mm),
        child: strip,
      ),
      if (hinge) const CustomPaint(painter: GameBoxJewelKnucklePainter()),
      if (!art.compact) const _ClearRim(),
    ]);
  }

  Widget _spineImage(ImageProvider spine) {
    final window = art.spineWindow;
    if (window != GameBoxArtLayout.full) {
      // The spine strip of a full cover sheet: standing, top at the top,
      // laid as its template asks (§ 24): never squeezed unless the
      // template's spine is far wider than the case's.
      final aspect = art.spineAspect;
      if (aspect == null || !aspect.isFinite || aspect <= 0 || art.spineFit == GameBoxSpineFit.stretch) {
        return _crop(spine, window);
      }
      final strip = SizedBox(width: aspect * 1000, height: 1000, child: _crop(spine, window));
      if (art.spineFit == GameBoxSpineFit.trimFold) {
        return ClipRect(child: FittedBox(fit: BoxFit.cover, clipBehavior: Clip.hardEdge, child: strip));
      }
      return ColoredBox(
        color: Color.lerp(_neutralSpine, Colors.white, 0.7)!,
        child: FittedBox(fit: BoxFit.contain, child: strip),
      );
    }
    return art.spineLandscape
        ? RotatedBox(quarterTurns: 1, child: _image(spine, BoxFit.fill))
        : _image(spine, BoxFit.fill);
  }

  // Edges ---------------------------------------------------------------------

  Widget _plasticEdge({bool ridged = false, bool seam = false, required double mm}) {
    return CustomPaint(
      painter: GameBoxEdgePainter(
        color: _clear ? _clearPlastic : _edge,
        ridged: ridged,
        seam: seam,
        cardboard: _cardboard,
        clear: _clear,
        pxPerMm: mm,
      ),
    );
  }

  /// A clear case seen on its edge: the plastic's own tint over the white
  /// inner side of the cover sheet.
  Color get _clearPlastic => Color.lerp(_profile.caseColor, const Color(0xFF9AA3AB), 0.28)!;

  Color get _clearEdgeColor => Color.lerp(_tray, const Color(0xFF8A8F96), 0.22)!;

  Widget _clearEdge(double mm) => Stack(fit: StackFit.expand, children: [
        ColoredBox(color: _clearEdgeColor),
        if (!art.compact) const _ClearRim(),
      ]);

  // Support -------------------------------------------------------------------

  /// Resolved original physical medium metadata for this box. Uses the
  /// game-specific identity from [art] or [model] when available, and
  /// otherwise derives the platform's medium metadata from
  /// [PhysicalMediaCatalog] without introducing a synthetic visual source.
  PhysicalMediaIdentity? get _resolvedPhysicalMedia {
    if (_profile.support == GameBoxSupportKind.none) return null;
    final explicit = art.physicalMedia ?? model.physicalMedia;
    if (explicit != null) return explicit;
    if (!PhysicalMediaCatalog.hasProfile(_profile.id)) return null;
    final consoleProfile = PhysicalMediaCatalog.profileFor(_profile.id);
    if (consoleProfile.defaultMedium == PhysicalMediumKind.digital) return null;
    final hasSupportArt = art.support != null;
    final policy = hasSupportArt
        ? PhysicalMediaSourceRegistry.policyOf(
            PhysicalMediaSourceId.screenScraper,
          )
        : null;
    return PhysicalMediaIdentity(
      consoleProfile: consoleProfile,
      consoleDisplayName: consoleProfile.displayName,
      mediumKind: consoleProfile.defaultMedium,
      mediumShape: consoleProfile.mediumShape,
      isDigitalOnly: false,
      editionLabel: consoleProfile.defaultMedium.shortBadge,
      provenance: PhysicalMediaProvenance(
        sourceId: hasSupportArt ? PhysicalMediaSourceId.screenScraper : null,
        matchedBy: PhysicalMediaMatchBasis.platformDefault,
        attribution: policy?.attributionLine ?? '',
        licenseSummary: policy?.licenseSummary ?? '',
      ),
    );
  }

  Widget _supportFront(ProjectedFace f) {
    if (_profile.support == GameBoxSupportKind.none) {
      return const SizedBox.shrink();
    }
    final media = _resolvedPhysicalMedia;
    final Widget inner;
    if (media != null) {
      inner = PhysicalMediaWidget(
        identity: media,
        title: art.title,
        artOverride: art.support,
        useIdentityArt: false,
        showShadow: false,
        fillSurface: true,
      );
    } else {
      switch (_profile.support) {
        case GameBoxSupportKind.disc:
        case GameBoxSupportKind.miniDisc:
        case GameBoxSupportKind.umd:
          inner = GameBoxDiscFace(
            style: _profile.disc ?? const GameBoxDiscStyle(id: 'cd', diameter: 120),
            art: art.support,
          );
        case GameBoxSupportKind.cartridge:
        case GameBoxSupportKind.card:
        case GameBoxSupportKind.hucard:
          final style = _profile.cartridge;
          inner = style == null
              ? GameBoxMediaFace(kind: _profile.support, title: art.title)
              : GameBoxCartridgeFace(style: style, title: art.title, art: art.support);
        case GameBoxSupportKind.floppy:
        case GameBoxSupportKind.cassette:
          inner = GameBoxMediaFace(kind: _profile.support, title: art.title);
        case GameBoxSupportKind.none:
          return const SizedBox.shrink();
      }
    }
    final silhouette = model.supportSilhouette;
    if (silhouette == null) return inner;
    return GameBoxSupportFrontFrame(
      silhouette: silhouette,
      bodyColor: _supportEdgeColor,
      accentColor: media?.mediumShape.accentColor ?? const Color(0xFF94A3B8),
      dataSurfaceColor: media?.mediumShape.dataSurfaceColor,
      mediumKind: media?.mediumKind,
      hasArt: art.support != null,
      contentCrop: art.supportCrop,
      pxPerMm: f.pxPerMm,
      facing: f.facing,
      child: inner,
    );
  }

  /// The back of the support, drawn (docs/game-box-3d.md § 30 & § 31): no
  /// scan of it exists.
  Widget _supportBack(ProjectedFace f) {
    if (_profile.support == GameBoxSupportKind.none) {
      return const SizedBox.shrink();
    }
    final silhouette = model.supportSilhouette;
    final media = _resolvedPhysicalMedia;
    if (media != null) {
      final shape = media.mediumShape;
      if (media.mediumKind.isOpticalOrUmd) {
        final m = f.matrix.storage;
        final isUmd = media.mediumKind == PhysicalMediumKind.umd;
        final sheen = -math.atan2(m[1], m[0]) + (m[2] * 1.4 - m[6] * 1.4);
        return GameBoxDiscDataFace(
          style: GameBoxDiscStyle(
            id: shape.shapeId,
            diameter: shape.widthMm,
            hole: isUmd ? 11 : 15,
            shell: isUmd,
          ),
          black: media.consoleProfile.id == 'ps1',
          dataSurfaceColor: shape.dataSurfaceColor,
          dualRingGdRom: shape.dualRingGdRom,
          sheenAngle: sheen,
          silhouette: silhouette,
        );
      }
      if (media.mediumKind.isCartridgeOrCard) {
        final style = _profile.cartridge ??
            GameBoxCartridgeStyle(
              id: media.mediumKind == PhysicalMediumKind.huCard
                  ? 'hucard'
                  : (media.mediumKind == PhysicalMediumKind.gameCard
                        ? 'ds'
                        : media.consoleProfile.id),
              width: shape.widthMm,
              height: shape.heightMm,
              thickness: shape.thicknessMm,
              bodyColor: shape.bodyColor,
              cornerRadius: shape.cornerRadiusMm,
              cutCorner: shape.cutCorner,
            );
        return GameBoxCartridgeBack(
          style: style,
          bodyColorOverride: shape.bodyColor,
          cutCornerOverride: shape.cutCorner,
          rightLockTab: shape.rightLockTab,
          topArch: shape.topArch,
          isCardOverride: media.mediumKind == PhysicalMediumKind.gameCard,
          isHuCardOverride: media.mediumKind == PhysicalMediumKind.huCard,
          silhouette: silhouette,
        );
      }
      if (media.mediumKind == PhysicalMediumKind.floppyDisk) {
        return const GameBoxMediaBack(kind: GameBoxSupportKind.floppy);
      }
      if (media.mediumKind == PhysicalMediumKind.cassette) {
        return const GameBoxMediaBack(kind: GameBoxSupportKind.cassette);
      }
      return DecoratedBox(
        decoration: BoxDecoration(
          color: shape.bodyColor,
          border: Border.all(
            color: shape.accentColor.withValues(alpha: 0.45),
            width: 1,
          ),
        ),
      );
    }
    switch (_profile.support) {
      case GameBoxSupportKind.disc:
      case GameBoxSupportKind.miniDisc:
      case GameBoxSupportKind.umd:
        // The rainbow stays toward the light: responsive to yaw + pitch.
        final m = f.matrix.storage;
        final sheen = -math.atan2(m[1], m[0]) + (m[2] * 1.4 - m[6] * 1.4);
        return GameBoxDiscDataFace(
          style: _profile.disc ?? const GameBoxDiscStyle(id: 'cd', diameter: 120),
          // PlayStation discs are black.
          black: _profile.id == 'ps1',
          sheenAngle: sheen,
          silhouette: silhouette,
        );
      case GameBoxSupportKind.cartridge:
      case GameBoxSupportKind.card:
      case GameBoxSupportKind.hucard:
        final style = _profile.cartridge;
        if (style == null) return GameBoxMediaBack(kind: _profile.support);
        return GameBoxCartridgeBack(style: style, silhouette: silhouette);
      case GameBoxSupportKind.floppy:
      case GameBoxSupportKind.cassette:
        return GameBoxMediaBack(kind: _profile.support);
      case GameBoxSupportKind.none:
        return const SizedBox.shrink();
    }
  }

  /// The rim of a disc (black on the first PlayStation, cobalt blue on PS2 CD),
  /// a UMD's translucent shell, or a cartridge/card's authentic plastic.
  Color get _supportEdgeColor {
    final media = _resolvedPhysicalMedia;
    if (media != null) {
      if (media.mediumKind == PhysicalMediumKind.umd) {
        return const Color(0xFFDCE2EC);
      }
      if (media.mediumKind.isOpticalDisc) {
        return media.mediumShape.dataSurfaceColor;
      }
      return media.mediumShape.bodyColor;
    }
    final disc = _profile.disc;
    if (disc != null) {
      if (disc.shell) return const Color(0xFF2A2A30);
      return _profile.id == 'ps1' ? const Color(0xFF1A1A1E) : const Color(0xFFC9CED6);
    }
    return _profile.cartridge?.bodyColor ?? const Color(0xFF3A3A3E);
  }

  // Images --------------------------------------------------------------------

  static Widget _image(ImageProvider provider, BoxFit fit) => Image(
        image: provider,
        fit: fit,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: true,
        errorBuilder: (_, _, _) => const ColoredBox(color: Color(0xFF2A2A2E)),
      );

  /// Shows the [source] region (fractions) of an image, stretched to the box.
  static Widget _crop(ImageProvider provider, Rect source) => LayoutBuilder(
        builder: (context, c) => _window(
          _image(provider, BoxFit.fill),
          source,
          c.maxWidth,
          c.maxHeight,
        ),
      );

  /// Shows only [source] (fractions) of a surface laid out at full size.
  static Widget _window(Widget full, Rect source, double w, double h) {
    if (source == const Rect.fromLTWH(0, 0, 1, 1)) return full;
    final fullW = source.width <= 0 ? w : w / source.width;
    final fullH = source.height <= 0 ? h : h / source.height;
    if (!fullW.isFinite || !fullH.isFinite) return full;
    return ClipRect(
      child: OverflowBox(
        alignment: Alignment.topLeft,
        minWidth: fullW,
        maxWidth: fullW,
        minHeight: fullH,
        maxHeight: fullH,
        child: Transform.translate(
          offset: Offset(-source.left * fullW, -source.top * fullH),
          child: SizedBox(width: fullW, height: fullH, child: full),
        ),
      ),
    );
  }
}

/// Faint diagonal reflection of a clear sleeve or lid. It stays under 8 %
/// white and fades out before the middle of the face.
class _SleeveGloss extends StatelessWidget {
  const _SleeveGloss({this.strength = 1});
  final double strength;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            stops: const [0.0, 0.22, 0.42],
            colors: [
              Colors.white.withValues(alpha: math.min(0.08, 0.06 * strength)),
              Colors.white.withValues(alpha: math.min(0.04, 0.025 * strength)),
              Colors.white.withValues(alpha: 0),
            ],
          ),
        ),
      ),
    );
  }
}

/// The clear sleeve of a clear plastic case, over the printed cover: a faint
/// bright rim where the plastic turns, and a slightly darker line inside it.
/// It covers no more than the case's printing margin.
class _ClearSleeve extends StatelessWidget {
  const _ClearSleeve({required this.rim});
  final double rim;

  @override
  Widget build(BuildContext context) {
    final w = rim.clamp(0.6, 6.0).toDouble();
    return IgnorePointer(
      child: Stack(fit: StackFit.expand, children: [
        DecoratedBox(
          decoration: BoxDecoration(
            border: Border.all(color: Colors.white.withValues(alpha: 0.20), width: w),
          ),
        ),
        Padding(
          padding: EdgeInsets.all(w),
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(color: Colors.black.withValues(alpha: 0.10), width: math.max(0.5, w * 0.35)),
            ),
          ),
        ),
      ]),
    );
  }
}

/// The two long edges of a clear case's spine, where the front and back
/// panels meet the spine.
class _ClearSpineEdges extends StatelessWidget {
  const _ClearSpineEdges({required this.mm});
  final double mm;

  @override
  Widget build(BuildContext context) {
    final w = (0.55 * mm).clamp(0.5, 4.0).toDouble();
    return IgnorePointer(
      child: Row(children: [
        Container(width: w, color: Colors.white.withValues(alpha: 0.22)),
        const Spacer(),
        Container(width: w, color: Colors.white.withValues(alpha: 0.16)),
      ]),
    );
  }
}

/// Bright edges of clear polystyrene.
class _ClearRim extends StatelessWidget {
  const _ClearRim();

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(color: Colors.white.withValues(alpha: 0.16), width: 0.8),
        ),
      ),
    );
  }
}

class _SilhouetteClipper extends CustomClipper<Path> {
  const _SilhouetteClipper(this.silhouette, {required this.mirroredX});

  final SupportSilhouette silhouette;
  final bool mirroredX;

  @override
  Path getClip(Size size) =>
      silhouette.buildClipPath(size, mirroredX: mirroredX, includeCenterHole: true);

  @override
  bool shouldReclip(_SilhouetteClipper old) =>
      old.mirroredX != mirroredX ||
      old.silhouette.contourKind != silhouette.contourKind ||
      old.silhouette.widthMm != silhouette.widthMm ||
      old.silhouette.heightMm != silhouette.heightMm ||
      old.silhouette.holeDiameterMm != silhouette.holeDiameterMm;
}
