import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/screens/armsx2/armsx2_metal_settings_screen.dart';
import 'package:neostation/services/armsx2_settings_service.dart';

class _AnyLocaleDelegate<T> extends LocalizationsDelegate<T> {
  const _AnyLocaleDelegate(this._load);

  final Future<T> Function(Locale locale) _load;

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<T> load(Locale locale) => _load(locale);

  @override
  bool shouldReload(covariant LocalizationsDelegate<T> old) => false;
}

const _materialTexts = _AnyLocaleDelegate<MaterialLocalizations>(
  DefaultMaterialLocalizations.load,
);
const _cupertinoTexts = _AnyLocaleDelegate<CupertinoLocalizations>(
  DefaultCupertinoLocalizations.load,
);

void main() {
  test('ARMSX2 defaults to Metal (17) and round-trips switching to Vulkan (14) and back', () async {
    final temp = await Directory.systemTemp.createTemp('armsx2-settings-test-');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    // Missing INI defaults strictly to Metal (17).
    final initial = await Armsx2SettingsService.load(rootOverride: temp);
    expect(initial.renderer, Armsx2Renderer.metal);
    expect(initial.renderer.iniValue, 17);
    expect(initial.upscaleMultiplier, 1.0);
    expect(initial.upscaler, 0);
    expect(initial.accurateBlendingUnit, 1);

    // Seed an INI with unrelated sections, comments and an unknown GS key.
    final ini = await Armsx2SettingsService.iniFile(rootOverride: temp);
    await ini.parent.create(recursive: true);
    await ini.writeAsString(
      '[Folders]\n'
      'Bios = /var/mobile/ARMSX2/BIOS\n'
      '\n'
      '[EmuCore/GS]\n'
      '# Custom comment preserved\n'
      'ShaderChainPreset = bundle:presets/crt.slangp\n'
      'Renderer = -1\n'
      '\n'
      '[SPU2/Output]\n'
      'Backend = SDL\n',
    );

    // Auto (-1) resolves to Metal default.
    final fromAuto = await Armsx2SettingsService.load(rootOverride: temp);
    expect(fromAuto.renderer, Armsx2Renderer.metal);

    // Switch to Vulkan (14) + tune Metal/Vulkan/GS parameters.
    final vulkanCustom = fromAuto.copyWith(
      renderer: Armsx2Renderer.vulkan,
      upscaleMultiplier: 2.5,
      upscaler: 2,
      textureUpscale: 1,
      maxAnisotropy: 8,
      fxaa: true,
      casMode: 2,
      casSharpness: 75,
      fsrSharpness: 65,
      accurateBlendingUnit: 2,
      hwDownloadMode: 5,
      precompilePipelines: true,
      coalesceRenderPasses: true,
      disableFramebufferFetch: true,
      overrideTextureBarriers: 1,
      depthFeedbackMode: 3,
      aspectRatio: '16:9',
      shadeBoost: true,
      shadeBoostBrightness: 60,
      halfPixelOffset: 4,
      tcOffsetX: -250,
    );
    await Armsx2SettingsService.save(vulkanCustom, rootOverride: temp);

    final rawAfterVulkan = await ini.readAsString();
    expect(rawAfterVulkan, contains('[Folders]\nBios = /var/mobile/ARMSX2/BIOS'));
    expect(rawAfterVulkan, contains('[SPU2/Output]\nBackend = SDL'));
    expect(rawAfterVulkan, contains('# Custom comment preserved'));
    expect(rawAfterVulkan, contains('ShaderChainPreset = bundle:presets/crt.slangp'));
    expect(rawAfterVulkan, contains('Renderer = 14'));
    expect(rawAfterVulkan, contains('upscale_multiplier = 2.5'));

    final reloadedVulkan = await Armsx2SettingsService.load(rootOverride: temp);
    expect(reloadedVulkan.renderer, Armsx2Renderer.vulkan);
    expect(reloadedVulkan.upscaleMultiplier, 2.5);
    expect(reloadedVulkan.upscaler, 2);
    expect(reloadedVulkan.textureUpscale, 1);
    expect(reloadedVulkan.maxAnisotropy, 8);
    expect(reloadedVulkan.fxaa, isTrue);
    expect(reloadedVulkan.casMode, 2);
    expect(reloadedVulkan.casSharpness, 75);
    expect(reloadedVulkan.fsrSharpness, 65);
    expect(reloadedVulkan.accurateBlendingUnit, 2);
    expect(reloadedVulkan.hwDownloadMode, 5);
    expect(reloadedVulkan.precompilePipelines, isTrue);
    expect(reloadedVulkan.coalesceRenderPasses, isTrue);
    expect(reloadedVulkan.disableFramebufferFetch, isTrue);
    expect(reloadedVulkan.overrideTextureBarriers, 1);
    expect(reloadedVulkan.depthFeedbackMode, 3);
    expect(reloadedVulkan.aspectRatio, '16:9');
    expect(reloadedVulkan.shadeBoost, isTrue);
    expect(reloadedVulkan.shadeBoostBrightness, 60);
    expect(reloadedVulkan.halfPixelOffset, 4);
    expect(reloadedVulkan.tcOffsetX, -250);

    // Switch back to Metal (17) with MetalFX Spatial (1) and quality Coolest (2).
    await Armsx2SettingsService.save(
      reloadedVulkan.copyWith(
        renderer: Armsx2Renderer.metal,
        gsSplitChoice: 1,
        upscaler: 1,
        metalFXQuality: 2,
      ),
      rootOverride: temp,
    );
    final backToMetal = await Armsx2SettingsService.load(rootOverride: temp);
    expect(backToMetal.renderer, Armsx2Renderer.metal);
    expect(backToMetal.gsSplitChoice, 1);
    expect(backToMetal.upscaler, 1);
    expect(backToMetal.metalFXQuality, 2);

    // Reset restores Metal default and stock defaults without losing unrelated sections.
    final reset = await Armsx2SettingsService.resetToDefaults(rootOverride: temp);
    expect(reset.renderer, Armsx2Renderer.metal);
    expect(reset.upscaleMultiplier, 1.0);
    expect(reset.upscaler, 0);
    expect(reset.precompilePipelines, isFalse);
    final rawAfterReset = await ini.readAsString();
    expect(rawAfterReset, contains('Bios = /var/mobile/ARMSX2/BIOS'));
    expect(rawAfterReset, contains('Renderer = 17'));
  });

  testWidgets('Armsx2MetalSettingsScreen displays Metal default and switches to Vulkan and back', (tester) async {
    final temp = await tester.runAsync(
      () => Directory.systemTemp.createTemp('armsx2-screen-test-'),
    );
    addTearDown(() {
      if (temp != null && temp.existsSync()) temp.deleteSync(recursive: true);
    });

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('fr'),
        supportedLocales: const [Locale('fr'), Locale('en')],
        localizationsDelegates: const [_materialTexts, _cupertinoTexts],
        home: Armsx2MetalSettingsScreen(
          rootOverride: temp,
          availabilityOverride: const Armsx2GraphicsAvailability(
            corePresent: true,
            metalAvailable: true,
            gpuName: 'Apple A18 Pro GPU',
            metalFXAvailable: true,
            moltenVKAvailable: true,
            defaultRenderer: Armsx2Renderer.metal,
          ),
        ),
      ),
    );
    Future<void> pumpUntilIdle({int maxHops = 40}) async {
      await tester.pump();
      for (var i = 0; i < maxHops; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.byType(CircularProgressIndicator).evaluate().isEmpty) {
          break;
        }
      }
      expect(find.byType(CircularProgressIndicator), findsNothing);
    }

    await pumpUntilIdle();

    expect(find.text('PS2 · Paramètres Metal & Vulkan'), findsOneWidget);
    expect(find.text('Apple A18 Pro GPU'), findsOneWidget);
    final selector = find.byKey(const ValueKey('armsx2-renderer-selector'));
    expect(selector, findsOneWidget);
    expect(
      tester.widget<SegmentedButton<Armsx2Renderer>>(selector).selected,
      {Armsx2Renderer.metal},
    );
    final metalSeg = find.descendant(of: selector, matching: find.text('Metal (Défaut)'));
    final vulkanSeg = find.descendant(of: selector, matching: find.text('Vulkan'));
    final swSeg = find.descendant(of: selector, matching: find.text('Logiciel'));
    expect(metalSeg, findsOneWidget);
    expect(vulkanSeg, findsOneWidget);
    expect(swSeg, findsOneWidget);

    await tester.ensureVisible(vulkanSeg);
    await tester.tap(vulkanSeg);
    await pumpUntilIdle();
    expect(
      tester.widget<SegmentedButton<Armsx2Renderer>>(selector).selected,
      {Armsx2Renderer.vulkan},
    );
    final afterVulkan = await tester.runAsync(
      () => Armsx2SettingsService.load(rootOverride: temp),
    );
    expect(afterVulkan!.renderer, Armsx2Renderer.vulkan);

    await tester.ensureVisible(metalSeg);
    await tester.tap(metalSeg);
    await pumpUntilIdle();
    expect(
      tester.widget<SegmentedButton<Armsx2Renderer>>(selector).selected,
      {Armsx2Renderer.metal},
    );
    final afterMetal = await tester.runAsync(
      () => Armsx2SettingsService.load(rootOverride: temp),
    );
    expect(afterMetal!.renderer, Armsx2Renderer.metal);
  });
}
