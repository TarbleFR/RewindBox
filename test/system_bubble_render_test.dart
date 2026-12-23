import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/my_systems.dart';
import 'package:neostation/providers/neo_assets_provider.dart';
import 'package:neostation/screens/systems_screen/my_systems_section/system_card.dart';
import 'package:neostation/themes/liquid_glass_theme.dart';
import 'package:neostation/utils/nav_tabs.dart';
import 'package:neostation/widgets/main_menu_tab_strip.dart';

void main() {
  for (final size in [const Size(844, 390), const Size(390, 844)]) {
    testWidgets(
      'production console bubbles retain artwork and readable names: $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final assets = NeoAssetsProvider();
        addTearDown(assets.dispose);
        final capture = GlobalKey();
        final art = File('assets/images/logos/32x.webp').absolute.path;
        await tester.pumpWidget(const MaterialApp(home: SizedBox()));
        final imageContext = tester.element(find.byType(SizedBox).last);
        // Finish real I/O before the production widgets subscribe from the
        // test's fake clock. Their existing cache keys are then reused.
        await tester.runAsync(() async {
          await precacheImage(
            ResizeImage(FileImage(File(art)), width: 512),
            imageContext,
          );
          await precacheImage(
            const ResizeImage(
              AssetImage('assets/images/logos/32x.webp'),
              width: 256,
            ),
            imageContext,
          );
        });
        await tester.pumpWidget(
          ScreenUtilInit(
            designSize: const Size(640, 480),
            builder: (_, child) => ChangeNotifierProvider.value(
              value: assets,
              child: MaterialApp(
                theme: ThemeData.dark(),
                home: MediaQuery(
                  data: MediaQueryData(size: size, disableAnimations: true),
                  child: RepaintBoundary(
                    key: capture,
                    child: Scaffold(
                      body: DecoratedBox(
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            colors: [Color(0xFF283B46), Color(0xFF0F161F)],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                        ),
                        child: Column(
                          children: [
                            Expanded(
                              child: Center(
                                child: SizedBox(
                                  width: size.width < 500 ? 200 : 230,
                                  height: size.width < 500 ? 260 : 290,
                                  child: SystemCard(
                                    info: SystemInfo(
                                      folderName: '32x',
                                      title: 'Sega 32X',
                                      customBackgroundPath: art,
                                    ),
                                    isSelected: true,
                                  ),
                                ),
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.all(12),
                              child: MainMenuTabStrip(
                                tabs: NavTab.values,
                                selected: NavTab.systems,

                                tabBuilder: (tab) => Padding(
                                  padding: EdgeInsets.all(8.r),
                                  child: NavTabIcon(
                                    spec: navTabSpec(tab),
                                    tint: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        // Decode the existing cached-image provider, not a replacement artwork.
        final image = tester.widget<Image>(find.byKey(ValueKey('${art}_0')));
        expect(image.fit, BoxFit.cover);
        await tester.pumpAndSettle();
        expect(find.text('Sega 32X'), findsOneWidget);
        expect(tester.getRect(find.text('Sega 32X')).height, greaterThan(0));
        expect(tester.takeException(), isNull);
        if (size.width > size.height) {
          await tester.runAsync(() async {
            final boundary =
                capture.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary;
            final bitmap = await boundary.toImage(pixelRatio: 1.5);
            try {
              final data = await bitmap.toByteData(
                format: ui.ImageByteFormat.png,
              );
              final target = File(
                'build/bubble-review/console-and-navigation.png',
              );
              await target.parent.create(recursive: true);
              await target.writeAsBytes(data!.buffer.asUint8List());
            } finally {
              bitmap.dispose();
            }
          });
        }
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets(
    'showSystemTitles hides console labels on Glacier and classic cards while keeping recent game title',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await FlutterLocalization.instance.ensureInitialized();
      FlutterLocalization.instance.init(
        mapLocales: [MapLocale('en', AppLocale.en)],
        initLanguageCode: 'en',
      );
      const size = Size(844, 390);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final assets = NeoAssetsProvider();
      addTearDown(assets.dispose);
      final art = File('assets/images/logos/32x.webp').absolute.path;
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      final imageContext = tester.element(find.byType(SizedBox).last);
      await tester.runAsync(() async {
        await precacheImage(
          ResizeImage(FileImage(File(art)), width: 512),
          imageContext,
        );
        await precacheImage(
          const ResizeImage(
            AssetImage('assets/images/logos/32x.webp'),
            width: 256,
          ),
          imageContext,
        );
      });
      await tester.pumpWidget(
        ScreenUtilInit(
          designSize: const Size(640, 480),
          builder: (_, _) => ChangeNotifierProvider.value(
            value: assets,
            child: MaterialApp(
              localizationsDelegates:
                  FlutterLocalization.instance.localizationsDelegates,
              supportedLocales: FlutterLocalization.instance.supportedLocales,
              theme: ThemeData.dark().copyWith(
                extensions: const [
                  LiquidGlassTheme(
                    settings: InterfaceStyleSettings(showSystemTitles: false),
                  ),
                ],
              ),
              home: MediaQuery(
                data: const MediaQueryData(size: size, disableAnimations: true),
                child: Scaffold(
                  body: Row(
                    children: [
                      SizedBox(
                        width: 150,
                        height: 150,
                        child: SystemCard(
                          glacierRadius: 5.r,
                          info: SystemInfo(
                            folderName: 'gb',
                            title: 'Game Boy',
                            customBackgroundPath: art,
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 150,
                        height: 150,
                        child: SystemCard(
                          glacierRadius: 5.r,
                          info: SystemInfo(
                            folderName: 'gc',
                            title: 'Resident Evil 4',
                            isGame: true,
                            customBackgroundPath: art,
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 150,
                        height: 150,
                        child: SystemCard(
                          info: SystemInfo(
                            folderName: '32x',
                            title: 'Sega 32X',
                            customBackgroundPath: art,
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 150,
                        height: 150,
                        child: SystemCard(
                          info: SystemInfo(
                            folderName: '32x_no_art',
                            primaryFolderName: '32x',
                            title: 'Sega 32X No Art',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Game Boy'), findsNothing);
      expect(find.text('Sega 32X'), findsNothing);
      expect(find.text('Sega 32X No Art'), findsNothing);
      expect(find.text('Resident Evil 4'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('glacier-card-title-scrim')),
        findsOneWidget,
      );
      final gbSemantics = tester.widget<Semantics>(
        find.byKey(const ValueKey('glacier-card-gb')),
      );
      expect(gbSemantics.properties.label, 'Game Boy');

      // Classic/NeoStation card with artwork omits the bottom footer (both
      // logo wordmark and title text) while keeping accessibility semantics.
      final classicArtCard = find.byKey(
        const ValueKey('system-card-art-only-32x'),
      );
      expect(classicArtCard, findsOneWidget);
      expect(
        tester.widget<Semantics>(classicArtCard).properties.label,
        'Sega 32X',
      );
      expect(
        find.descendant(
          of: classicArtCard,
          matching: find.byWidgetPredicate(
            (w) =>
                w is Image &&
                w.image is ResizeImage &&
                (w.image as ResizeImage).imageProvider is AssetImage,
          ),
        ),
        findsNothing,
      );

      // Classic/NeoStation card without artwork still centers the fallback
      // logo inside the card rather than leaving an empty square.
      final classicNoArtCard = find.byKey(
        const ValueKey('system-card-art-only-32x_no_art'),
      );
      expect(classicNoArtCard, findsOneWidget);
      expect(
        find.descendant(
          of: classicNoArtCard,
          matching: find.byWidgetPredicate(
            (w) =>
                w is Image &&
                w.image is ResizeImage &&
                (w.image as ResizeImage).imageProvider is AssetImage,
          ),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
