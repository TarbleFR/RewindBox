// The disc, UMD, card or cartridge as a solid with its authentic silhouette,
// taken out of the open box and turned in front of the camera
// (docs/game-box-3d.md § 30 & § 31).
import 'dart:math' as math;
import 'dart:ui' show Offset, Size;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/game_box/game_box_profile.dart';
import 'package:neostation/widgets/game_box/game_box_geometry.dart';
import 'package:neostation/widgets/game_box/game_box_scene.dart';
import 'package:neostation/widgets/game_box/game_box_surfaces.dart';
import 'package:neostation/widgets/physical_media/physical_media_widget.dart';

const _viewport = Size(400, 500);
const _pose = BoxPose(yaw: -0.22, pitch: 0.1);

GameBoxModel _model(String system) => GameBoxModel(GameBoxProfile.forSystem(system));

BoxOpening _open(GameBoxModel model) =>
    BoxOpening(lid: 1, support: model.profile.caseKind == GameBoxCaseKind.cardboard ? 1 : 0);

BoxProjector _projector(GameBoxModel model, BoxOpening opening) =>
    BoxProjector(model: model, viewport: _viewport, pose: _pose, opening: opening, outlineBlend: 1);

BoxOpening _held(GameBoxModel model, {BoxM3 spin = BoxM3.identity}) {
  final open = _open(model);
  final target = _projector(model, open).supportTakeTarget()!;
  return open.copyWith(supportTake: 1, supportTakeTarget: target, supportSpin: spin);
}

/// Screen corners of [f] (top-left, top-right, bottom-right, bottom-left).
List<Offset> _quad(ProjectedFace f) {
  final m = f.matrix.storage;
  Offset at(double x, double y) {
    final w = m[3] * x + m[7] * y + m[15];
    return Offset((m[0] * x + m[4] * y + m[12]) / w, (m[1] * x + m[5] * y + m[13]) / w);
  }

  return [at(0, 0), at(f.width, 0), at(f.width, f.height), at(0, f.height)];
}

Offset _centre(List<Offset> q) => q.reduce((a, b) => a + b) / q.length.toDouble();

void main() {
  test('a disc is a solid: label, data side, outer rim and inner spindle hole lit as smooth curves', () {
    for (final (segments, rim, hole) in [(8, 48, 24), (3, 16, 12)]) {
      final model = GameBoxModel(GameBoxProfile.forSystem('ps2'), cornerSegments: segments);
      final faces = model.supportFaces();
      final front = faces.singleWhere((f) => f.id == 'support.front');
      final back = faces.singleWhere((f) => f.id == 'support.back');
      expect(front.normal.z, closeTo(-1, 1e-9), reason: 'the label toward the viewer');
      expect(back.normal.z, closeTo(1, 1e-9));
      expect((back.origin.z - front.origin.z), closeTo(1.2, 1e-9), reason: 'its thickness');
      final rims = faces.where((f) => f.id.startsWith('support.rim')).toList();
      expect(rims, hasLength(rim));
      for (var i = 0; i < rims.length; i++) {
        final a = rims[i], b = rims[(i + 1) % rims.length];
        expect(a.normalEnd!.x, closeTo(b.normalStart!.x, 1e-9), reason: 'facets meet without a step');
        expect(a.normalEnd!.y, closeTo(b.normalStart!.y, 1e-9));
        expect(a.edgeRole, SupportEdgeRole.rim);
        // Each outer facet faces out of the disc.
        final c = a.center;
        expect(a.normal.dot(BoxV3(c.x, c.y, 0).normalized), greaterThan(0.99));
      }
      final holes = faces.where((f) => f.id.startsWith('support.hole')).toList();
      expect(holes, hasLength(hole));
      for (final h in holes) {
        expect(h.edgeRole, SupportEdgeRole.innerHole);
        final c = h.center;
        // Inner spindle hole faces point inward toward the disc center.
        expect(h.normal.dot(BoxV3(-c.x, -c.y, 0).normalized), greaterThan(0.99));
      }
    }
  });

  test('authentic silhouettes: 3DS lock tab, PSP D-shell UMD, GB top-right notch, GBA lip, arches, NES neck', () {
    for (final system in ['3ds', 'ds', 'switch', 'psp', 'gb', 'gba', 'snes', 'n64', 'nes']) {
      final model = _model(system);
      final sil = model.supportSilhouette!;
      final faces = model.supportFaces();
      final front = faces.singleWhere((f) => f.id == 'support.front');
      expect(front.cornerRadius, greaterThan(0), reason: '$system: rounded like its shell');
      final sides = faces.where((f) => f.id.startsWith('support.side')).toList();
      expect(sides, isNotEmpty, reason: system);
      for (final f in sides) {
        expect(f.normal.z.abs(), lessThan(1e-9), reason: '$system: sides stand across the thickness');
        // Exact clockwise outward normal (safe on concave tabs, lips, and steps).
        final expectedOut = BoxV3(f.u.y, -f.u.x, 0).normalized;
        expect(f.normal.dot(expectedOut), greaterThan(0.99), reason: '$system ${f.id} faces outward');
      }

      switch (system) {
        case '3ds':
          expect(sil.contourKind, SupportContourKind.n3dsCard);
          expect(sil.thicknessMm, closeTo(3.8, 0.05));
          expect(sides.where((f) => f.edgeRole == SupportEdgeRole.tab), isNotEmpty);
          expect(sides.where((f) => f.edgeRole == SupportEdgeRole.chamfer), isNotEmpty);
          expect(sides.where((f) => f.edgeRole == SupportEdgeRole.bottomConnector), hasLength(1));
        case 'psp':
          expect(sil.contourKind, SupportContourKind.umd);
          expect(sides.where((f) => f.edgeRole == SupportEdgeRole.arch), isNotEmpty);
        case 'gb':
          expect(sil.contourKind, SupportContourKind.gbCart);
          final chamfers = sides.where((f) => f.edgeRole == SupportEdgeRole.chamfer).toList();
          expect(chamfers, hasLength(1), reason: 'authentic DMG-01 top-right notch');
          expect(chamfers.single.normal.x, greaterThan(0));
          expect(chamfers.single.normal.y, lessThan(0), reason: 'top right corner');
        case 'gba':
          expect(sil.contourKind, SupportContourKind.gbaCart);
          expect(sides.where((f) => f.edgeRole == SupportEdgeRole.arch), isNotEmpty);
          expect(sides.where((f) => f.edgeRole == SupportEdgeRole.bottomConnector), hasLength(1));
        case 'snes':
        case 'n64':
          expect(sil.contourKind, SupportContourKind.archedCart);
          expect(sides.where((f) => f.edgeRole == SupportEdgeRole.arch), isNotEmpty);
        case 'nes':
          expect(sil.contourKind, SupportContourKind.nesCart);
          expect(sides.where((f) => f.edgeRole == SupportEdgeRole.bottomConnector), hasLength(1));
        case 'switch':
          expect(sil.contourKind, SupportContourKind.switchCard);
          expect(sides.where((f) => f.edgeRole == SupportEdgeRole.tab), isNotEmpty);
        case 'ds':
          expect(sil.contourKind, SupportContourKind.dsCard);
          expect(sides.where((f) => f.edgeRole == SupportEdgeRole.chamfer), isNotEmpty);
      }
    }
  });

  test('held support uses macro framing without wide-angle thickness bloat', () {
    final model = _model('3ds');
    final heldFront = _projector(model, _held(model)).project();
    final frontFace = heldFront.singleWhere((f) => f.face.id == 'support.front');
    final fq = _quad(frontFace);
    final frontW = (fq[1] - fq[0]).distance;

    // Rotated 90° to show its left edge: apparent thickness matches real 3.8 / 35 mm ratio.
    final heldSide = _projector(model, _held(model, spin: BoxM3.rotationY(-math.pi / 2))).project();
    final sideWall = heldSide.firstWhere((f) => f.face.surface == BoxSurface.supportEdge && f.face.edgeRole == SupportEdgeRole.left);
    final sq = _quad(sideWall);
    final edgeThickness = (sq[3] - sq[0]).distance;

    final (sw, _, st, _) = model.fittedSupportSize!;
    final realRatio = st / sw;
    final shownRatio = edgeThickness / frontW;
    expect(shownRatio, closeTo(realRatio, realRatio * 0.15),
        reason: 'macro distance keeps 3DS card thin instead of fisheye soap-bar distortion');
  });

  test('half-space separation: visible cap is always drawn after all support side walls', () {
    for (final system in ['ps2', '3ds', 'psp', 'gba', 'nes']) {
      final model = _model(system);
      for (final spin in [
        BoxM3.rotationY(0.55) * BoxM3.rotationX(0.25),
        BoxM3.rotationY(math.pi - 0.55) * BoxM3.rotationX(-0.25),
      ]) {
        final faces = _projector(model, _held(model, spin: spin))
            .project()
            .where((f) => f.part.id == 'support')
            .toList();
        expect(faces, isNotEmpty, reason: system);
        final last = faces.last.face.surface;
        expect(last == BoxSurface.supportFront || last == BoxSurface.supportBack, isTrue,
            reason: '$system cap stays above concave/inner side walls');
        final earlierCaps = faces.take(faces.length - 1).where(
              (f) => f.face.surface == BoxSurface.supportFront || f.face.surface == BoxSurface.supportBack,
            );
        expect(earlierCaps, isEmpty, reason: '$system only one cap visible at a time');
      }
    }
  });

  test('taken, the support faces the camera squarely in the middle of the view, and fills it', () {
    for (final system in ['ps2', 'gc', 'snes', 'ds', '3ds', 'psp']) {
      final model = _model(system);
      final faces = _projector(model, _held(model)).project();
      final front = faces.singleWhere((f) => f.face.id == 'support.front');
      final quad = _quad(front);
      expect(_centre(quad).dx, closeTo(_viewport.width / 2, 2), reason: system);
      expect(_centre(quad).dy, closeTo(_viewport.height / 2, 2), reason: system);
      expect(front.facing, closeTo(1, 0.01), reason: '$system: square to the camera');
      expect(quad[1].dy - quad[0].dy, closeTo(0, 0.5), reason: '$system: level');
      final (w, h, _, round) = model.fittedSupportSize!;
      final extent = round ? w : math.sqrt(w * w + h * h);
      final shown = (quad[1] - quad[0]).distance * extent / w;
      expect(shown, closeTo(0.72 * _viewport.width, 0.02 * _viewport.width), reason: '$system: its extent fills the view');
      expect(faces.last.part.id, 'support', reason: '$system: drawn over the box');
    }
  });

  test('the box keeps its framing while its support is out', () {
    for (final system in ['ps2', 'snes', 'ds', '3ds', 'psp']) {
      final model = _model(system);
      final open = _projector(model, _open(model));
      final held = _projector(model, _held(model));
      expect(held.scale, closeTo(open.scale, 1e-9), reason: system);
      expect(held.offsetX, closeTo(open.offsetX, 1e-9), reason: system);
      expect(held.offsetY, closeTo(open.offsetY, 1e-9), reason: system);
    }
  });

  test('a turn of the held support is a turn about its centre and the axes of the screen', () {
    final model = _model('snes');
    ProjectedFace? face(BoxOpening o, String id) {
      for (final f in _projector(model, o).project()) {
        if (f.face.id == id) return f;
      }
      return null;
    }

    // Turned to the right (as a drag to the right does): its right side goes away.
    final right = face(_held(model, spin: BoxM3.rotationY(-0.6)), 'support.front')!;
    final q = _quad(right);
    expect((q[2] - q[1]).distance, lessThan((q[3] - q[0]).distance));
    // Tilted forward (a drag down): its bottom goes away.
    final down = _quad(face(_held(model, spin: BoxM3.rotationX(0.6)), 'support.front')!);
    expect((down[2] - down[3]).distance, lessThan((down[1] - down[0]).distance));
    // Half a turn: the back, upright and not mirrored; the label is hidden.
    final turned = _held(model, spin: BoxM3.rotationY(math.pi));
    expect(face(turned, 'support.front'), isNull);
    final back = _quad(face(turned, 'support.back')!);
    expect(back[1].dx, greaterThan(back[0].dx), reason: 'not mirrored');
    expect(back[3].dy, greaterThan(back[0].dy), reason: 'upright');
    // Whatever the turn, it stays in the middle.
    for (final spin in [BoxM3.rotationY(1.1), BoxM3.rotationX(-0.9) * BoxM3.rotationY(2.4)]) {
      final centre = _projector(model, _held(model, spin: spin)).supportCenter!;
      expect(centre.dx, closeTo(_viewport.width / 2, 3));
      expect(centre.dy, closeTo(_viewport.height / 2, 3));
    }
  });

  test('a touch finds a disc inside its circle, a UMD inside its D-arch, and never behind the box', () {
    final ps2 = _model('ps2');
    final held = _projector(ps2, _held(ps2));
    const c = Offset(200, 250);
    expect(held.hitsSupport(c), isTrue);
    final r = (_quad(held.project().singleWhere((f) => f.face.id == 'support.front'))[1] -
                _quad(held.project().singleWhere((f) => f.face.id == 'support.front'))[0])
            .distance /
        2;
    expect(held.hitsSupport(c + Offset(r * 0.95, 0)), isTrue);
    expect(held.hitsSupport(c + Offset(r * 0.9, r * 0.9)), isFalse, reason: 'the corner of its square is not the disc');

    final psp = _model('psp');
    final heldUmd = _projector(psp, _held(psp));
    final umdQ = _quad(heldUmd.project().singleWhere((f) => f.face.id == 'support.front'));
    expect(heldUmd.hitsSupport(c), isTrue);
    // Upper-left corner of the bounding box lies outside the semicircular D-arch.
    expect(heldUmd.hitsSupport(umdQ[0] + const Offset(2, 2)), isFalse, reason: 'outside the UMD D-arch');

    final snes = _model('snes');
    final open = _projector(snes, _open(snes));
    final front = open.project().singleWhere((f) => f.face.id == 'support.front');
    final q = _quad(front);
    final top = Offset((q[0].dx + q[1].dx) / 2, q[0].dy + 4);
    final low = Offset((q[3].dx + q[2].dx) / 2, q[3].dy - 4);
    expect(open.hitsSupport(top), isTrue, reason: 'the part standing out of the box');
    expect(open.hitsSupport(low), isFalse, reason: 'the part inside, behind the box front');
  });

  test('put back, the support lies where it was taken from', () {
    for (final system in ['ps2', 'snes', 'ds', '3ds', 'psp']) {
      final model = _model(system);
      final rest = model.parts(_open(model)).firstWhere((p) => p.id == 'support');
      final back = model.parts(_held(model, spin: BoxM3.rotationY(2)).copyWith(supportTake: 0)).firstWhere((p) => p.id == 'support');
      expect(back.transform.translation.length, closeTo(0, 1e-9), reason: system);
      expect(back.faces.first.origin.z, closeTo(rest.faces.first.origin.z, 1e-9), reason: system);
      expect(back.layer, rest.layer);
    }
  });

  testWidgets('GameBoxScene renders authentic front and back for all media families cleanly', (tester) async {
    for (final system in ['3ds', 'psp', 'ps2', 'gba', 'snes', 'nes', 'gb', 'switch']) {
      final model = _model(system);
      for (final spin in [BoxM3.identity, BoxM3.rotationY(math.pi)]) {
        await tester.pumpWidget(MaterialApp(
          home: SizedBox.fromSize(
            size: _viewport,
            child: GameBoxScene(
              model: model,
              art: const GameBoxArt(title: 'Test Game'),
              pose: _pose,
              opening: _held(model, spin: spin),
              outlineBlend: 1,
            ),
          ),
        ));
        await tester.pump();
        expect(find.byType(GameBoxScene), findsOneWidget, reason: system);
        if (spin == BoxM3.identity) {
          expect(find.byType(GameBoxSupportFrontFrame), findsOneWidget, reason: '$system front wrapped');
          // Keep PhysicalMediaWidget strictly free of CustomPaint descendants.
          final pmw = find.byType(PhysicalMediaWidget);
          if (pmw.evaluate().isNotEmpty) {
            expect(
              find.descendant(of: pmw, matching: find.byType(CustomPaint)),
              findsNothing,
              reason: '$system PhysicalMediaWidget stays CustomPaint-free',
            );
          }
        }
      }
    }
  });
}
