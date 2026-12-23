import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/responsive.dart';

void main() {
  Future<BuildContext> pumpWithMedia(
    WidgetTester tester, {
    required Size size,
    List<DisplayFeature> displayFeatures = const <DisplayFeature>[],
  }) async {
    late BuildContext captured;
    await tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(size: size, displayFeatures: displayFeatures),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Builder(
            builder: (context) {
              captured = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    return captured;
  }

  testWidgets('standard iPhone 16 Pro Max is not flagged as foldable unfolded', (
    tester,
  ) async {
    final portrait = await pumpWithMedia(tester, size: const Size(440, 956));
    expect(Responsive.isFoldableUnfolded(portrait), isFalse);
    expect(Responsive.isCompactFoldedOuter(portrait), isTrue);
    expect(Responsive.hingeBounds(portrait), isNull);
    expect(Responsive.getThemesCrossAxisCount(portrait), 3);

    final landscape = await pumpWithMedia(tester, size: const Size(956, 440));
    expect(Responsive.isFoldableUnfolded(landscape), isFalse);
    expect(Responsive.isHandheldLarge(landscape), isTrue);
    expect(Responsive.getThemesCrossAxisCount(landscape), 5);
  });

  testWidgets('iPhone Duo 5.4" outer folded screen adapts compact columns', (
    tester,
  ) async {
    final outerPortrait = await pumpWithMedia(
      tester,
      size: const Size(466, 678),
    );
    expect(Responsive.isFoldableUnfolded(outerPortrait), isFalse);
    expect(Responsive.isCompactFoldedOuter(outerPortrait), isTrue);
    expect(Responsive.getThemesCrossAxisCount(outerPortrait), 3);
    expect(Responsive.getAndroidAppsCrossAxisCount(outerPortrait), 4);
    expect(Responsive.clampSystemsColumnsForViewport(outerPortrait, 7), 4);

    final outerLandscape = await pumpWithMedia(
      tester,
      size: const Size(678, 466),
    );
    expect(Responsive.isFoldableUnfolded(outerLandscape), isFalse);
    expect(Responsive.isHandheldSmall(outerLandscape), isTrue);
    expect(Responsive.getThemesCrossAxisCount(outerLandscape), 4);
    expect(Responsive.clampSystemsColumnsForViewport(outerLandscape, 7), 5);
  });

  testWidgets('iPhone Duo 7.6" inner unfolded canvas is detected flat & hinged', (
    tester,
  ) async {
    final innerPortrait = await pumpWithMedia(
      tester,
      size: const Size(626, 890),
    );
    expect(Responsive.isFoldableUnfolded(innerPortrait), isTrue);
    expect(Responsive.isHandheldSmall(innerPortrait), isTrue);
    expect(Responsive.getThemesCrossAxisCount(innerPortrait), 4);

    final innerLandscape = await pumpWithMedia(
      tester,
      size: const Size(890, 626),
    );
    expect(Responsive.isFoldableUnfolded(innerLandscape), isTrue);
    expect(Responsive.isHandheldLarge(innerLandscape), isTrue);
    expect(Responsive.getThemesCrossAxisCount(innerLandscape), 5);
    expect(Responsive.clampSystemsColumnsForViewport(innerLandscape, 7), 7);

    const hingeRect = Rect.fromLTWH(0, 436, 626, 18);
    final hinged = await pumpWithMedia(
      tester,
      size: const Size(626, 890),
      displayFeatures: const <DisplayFeature>[
        DisplayFeature(
          bounds: hingeRect,
          type: DisplayFeatureType.hinge,
          state: DisplayFeatureState.postureHalfOpened,
        ),
      ],
    );
    expect(Responsive.isFoldableUnfolded(hinged), isTrue);
    expect(Responsive.hingeBounds(hinged), hingeRect);
  });
}
