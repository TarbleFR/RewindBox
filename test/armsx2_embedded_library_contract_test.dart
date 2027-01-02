import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('embedded ARMSX2 PS2 library contract stays Files-visible', () {
    final storage = File(
      'lib/services/armsx2_internal_service.dart',
    ).readAsStringSync();
    final systems = File(
      'lib/repositories/system_repository.dart',
    ).readAsStringSync();
    final list = File(
      'lib/screens/game_screen/my_games_list.dart',
    ).readAsStringSync();
    final core = File(
      'packages/armsx2_internal_bridge/core/ARMSX2Core.mm',
    ).readAsStringSync();
    final launcher = File(
      'lib/services/stikjit_armsx2_service.dart',
    ).readAsStringSync();

    expect(storage, contains("path.join(documents.path, 'ARMSX2')"));
    expect(storage, contains("path.join(root.path, 'Games')"));
    expect(storage, contains("path.join(root.path, 'BIOS')"));
    expect(storage, contains("path.join(root.path, 'Saves')"));
    expect(storage, contains('importGames()'));
    expect(storage, contains('importBios()'));

    expect(systems, contains("const <String>['ps2', 'ps3']"));
    expect(list, contains('_isArmsx2Library'));
    expect(list, contains('_buildEmbeddedArmsx2ImportAction'));

    expect(core, contains('folder(saves_root,r.data,"Saves")'));
    expect(core, contains('folder(EmuFolders::MemoryCards,saves_root,"Memory Cards")'));
    expect(core, contains('folder(EmuFolders::Savestates,saves_root,"Savestates")'));

    expect(launcher, contains('Armsx2InternalService.ensureLayout()'));
    expect(launcher, contains("outside NeoStation/ARMSX2/Games"));
    expect(launcher, isNot(contains('resolveBookmarkedFolder')));
  });

  test('PS2 embedded library hides recursive scan and supports guarded long press deletion', () {
    final dialog = File(
      'lib/widgets/system_emulator_settings_dialog.dart',
    ).readAsStringSync();
    final tabs = File(
      'lib/widgets/system_emulator_settings_dialog/tabs.dart',
    ).readAsStringSync();
    final list = File(
      'lib/screens/game_screen/game_list_view.dart',
    ).readAsStringSync();
    final deletion = File(
      'lib/widgets/armsx2_multi_delete_dialog.dart',
    ).readAsStringSync();

    expect(dialog, contains('_showsRecursiveScan'));
    // Switch 2 joined the embedded libraries without a recursive scan (6d492d75).
    expect(dialog, contains("{'gc', 'wii', 'ps2', 'ps3', 'switch2'}"));
    expect(tabs, contains('if (_showsRecursiveScan)'));
    expect(list, contains('Armsx2MultiDeleteDialog.show'));
    expect(deletion, contains('linkedArmsx2GameFolderPath'));
    expect(deletion, contains('refreshArmsx2InternalLibrary'));
    expect(deletion, contains("systemFolderName: 'ps2'"));
    expect(deletion, isNot(contains('savesDirectory()')));
    expect(deletion, isNot(contains('biosDirectory()')));
  });

  test('embedded ARMSX2 game surface exposes touch controls and native game tools', () {
    final abi = File(
      'packages/armsx2_internal_bridge/ios/Classes/ARMSX2CoreABI.h',
    ).readAsStringSync();
    final plugin = File(
      'packages/armsx2_internal_bridge/ios/Classes/Armsx2InternalBridgePlugin.mm',
    ).readAsStringSync();
    final core = File(
      'packages/armsx2_internal_bridge/core/ARMSX2Core.mm',
    ).readAsStringSync();
    final sessionMenu = File(
      'packages/armsx2_internal_bridge/ios/Classes/Armsx2SessionMenu.mm',
    ).readAsStringSync();

    expect(abi, contains('NEO_ARMSX2_ABI_VERSION 11u'));
    // ABI 10: Metal & Vulkan graphics parameters and renderer switching.
    expect(abi, contains('get_graphics_settings_json'));
    expect(abi, contains('set_graphics_setting'));
    expect(abi, contains('NEO_ARMSX2_RENDERER_METAL 17'));
    expect(abi, contains('NEO_ARMSX2_RENDERER_VULKAN 14'));
    expect(core, contains('ARMSX2MetalSettings.inc'));
    expect(plugin, contains('get_graphics_settings_json'));
    expect(plugin, contains('graphicsAvailability'));
    expect(sessionMenu, contains('armsx2.menu.metalVulkan'));
    expect(sessionMenu, contains('ARMSX2MenuMetalVulkan'));
    // ABI 8 (Build 485): HD replacement textures of the running game.
    expect(abi, contains('get_texture_replacements_json'));
    expect(abi, contains('set_texture_replacements'));
    expect(abi, contains('reload_texture_replacements'));
    expect(abi, contains('set_texture_boot_preferences'));
    expect(abi, contains('expand_texture_archive'));
    expect(core, contains('ARMSX2TextureReplacements.inc'));
    expect(plugin, contains('set_texture_boot_preferences'));
    expect(sessionMenu, contains('armsx2.menu.hdTextures'));
    expect(abi, contains('get_blending_accuracy_json'));
    expect(abi, contains('set_blending_accuracy'));
    expect(abi, contains('NEO_ARMSX2_BLENDING_SCOPE_DEFAULT'));
    expect(core, contains('ARMSX2BlendingAccuracy.inc'));
    expect(plugin, contains('get_blending_accuracy_json'));
    expect(plugin, contains('"blendingDefault"'));
    expect(sessionMenu, contains('Précision du blending'));
    expect(sessionMenu, contains('ARMSX2MenuBlending'));
    expect(abi, contains('NEO_ARMSX2_BOOT_BIOS'));
    expect(abi, contains('set_upscale_multiplier'));
    expect(abi, contains('set_aspect_ratio'));
    expect(abi, contains('set_cheats_enabled'));
    expect(abi, contains('get_available_patches_json'));
    expect(abi, contains('set_patch_state'));
    expect(sessionMenu, contains('Available Patches'));
    expect(sessionMenu, contains('Patches disponibles'));
    expect(abi, contains('save_state'));
    expect(abi, contains('load_state'));
    expect(abi, contains('get_retroachievements_state_json'));
    for (final retired in const [
      'set_retroachievements_option',
      'login_retroachievements',
      'logout_retroachievements',
    ]) {
      expect(abi, isNot(contains(retired)));
      expect(plugin, isNot(contains(retired)));
      expect(core, isNot(contains(retired)));
    }
    expect(abi, contains('NeoARMSX2RALaunchConfiguration'));
    expect(abi, contains('const NeoARMSX2RALaunchConfiguration* achievements'));
    expect(abi, contains('get_graphics_hacks_json'));
    expect(abi, contains('set_graphics_hack'));

    expect(plugin, contains('armsx2-touch-controls'));
    expect(plugin, contains('armsx2-game-menu'));
    expect(plugin, contains('presentSessionMenuForController'));
    expect(plugin, contains('UIModalPresentationOverFullScreen'));
    expect(plugin, contains('line.3.horizontal'));
    expect(plugin, isNot(contains('[UIImage systemImageNamed:@"xmark"]')));
    expect(plugin, isNot(contains('[UIImage systemImageNamed:@"slider.horizontal.3"]')));
    expect(sessionMenu, contains('UITableViewStyleInsetGrouped'));
    expect(sessionMenu, contains('Commandes tactiles'));
    expect(sessionMenu, contains('Résolution interne'));
    expect(sessionMenu, contains('Format d’écran'));
    expect(sessionMenu, contains('Hacks graphiques'));
    expect(sessionMenu, contains('Recharger cheats / patches'));
    expect(sessionMenu, contains('Sauvegarder un état'));
    expect(sessionMenu, contains('Charger un état'));
    expect(sessionMenu, contains('Reprendre le jeu'));
    expect(sessionMenu, contains('Quitter le jeu'));

    expect(core, contains('setPerGameINIFloat:@"EmuCore/GS"'));
    expect(core, contains('setPerGameINIString:@"EmuCore/GS"'));
    expect(core, contains('setPerGameINIBool:@"EmuCore"'));
    expect(core, contains('saveStateToSlot'));
    expect(core, contains('loadStateFromSlot'));
  });

  test('ARMSX2 exit is host-safe and RA uses the central immutable launch policy', () {
    final core = File(
      'packages/armsx2_internal_bridge/core/ARMSX2Core.mm',
    ).readAsStringSync();
    final plugin = File(
      'packages/armsx2_internal_bridge/ios/Classes/Armsx2InternalBridgePlugin.mm',
    ).readAsStringSync();
    final sessionMenu = File(
      'packages/armsx2_internal_bridge/ios/Classes/Armsx2SessionMenu.mm',
    ).readAsStringSync();
    final policy = File(
      'packages/armsx2_internal_bridge/core/ARMSX2RALaunchSettings.h',
    ).readAsStringSync();
    expect(File(
      'packages/armsx2_internal_bridge/ios/Classes/Armsx2RetroAchievementsMenu.mm',
    ).existsSync(), isFalse);

    expect(core, contains('r.phase=Phase::Stopping'));
    expect(core, contains('VMManager::SetState(VMState::Stopping)'));
    expect(core, contains('initialize_sdl=!r.sdl_initialized'));
    expect(core, isNot(contains('SDL_QuitSubSystem(')));
    expect(core, isNot(contains('if (!si.ContainsValue("Achievements","Enabled"))')));
    expect(core, contains('ARMSX2RALaunchPolicy::Copy(config->achievements)'));
    expect(core, contains('LAYER_CMDLINE, r.achievement_launch.get()'));
    expect(core, contains('r.achievements.Clear()'));
    expect(core, contains('parameters.disable_achievements_hardcore_mode=false'));
    expect(core, contains('[ARMSX2Bridge retroAchievementsState]'));
    expect(core, isNot(contains('[ARMSX2Bridge loginRetroAchievementsWithUsername:')));
    expect(plugin, contains('RBRATakeLaunchConfiguration(args, @"armsx2")'));
    expect(plugin, contains('RBRAPublishSessionState(configuration'));
    expect(plugin, contains('RBRAEndSession(configuration)'));
    expect(plugin, contains('config.achievements = &ra'));
    expect(policy, contains('policy.notifications = policy.enabled'));
    expect(policy, contains('HardcoreGuard()'));
    expect(plugin, contains('hardcoreGuardActive'));
    expect(plugin, contains('gameLoaded && [state[@"hasAchievements"] boolValue]'));

    expect(plugin, contains('stopInProgress'));
    expect(plugin, contains('dismissGameControllerWithCompletion'));
    expect(plugin, contains('dismissViewControllerAnimated:NO completion:releaseView'));
    expect(plugin, contains('RetroAchievements'));
    expect(plugin, contains('presentSessionMenuForController'));
    expect(plugin, contains('invokeMethod:@"sessionEnded"'));
    expect(plugin, isNot(contains('showsMenuAsPrimaryAction = YES')));

    expect(sessionMenu, contains('UITableViewStyleInsetGrouped'));
    expect(sessionMenu, isNot(contains('@"retroachievements"')));
    expect(sessionMenu, isNot(contains('performRetroAchievementsCommand')));
    expect(plugin, isNot(contains('performRetroAchievementsCommand')));
    expect(plugin, contains('RBAchievementPresent(owner'));
    expect(plugin, contains('active.achievementConfiguration == configuration'));
    expect(sessionMenu, contains('RBRALocalizedText(@"hardcoreBlocked", self.localeIdentifier)'));
  });

  test('ARMSX2 launch teardown blocks duplicate play and AVPlayer audio leaks', () {
    final launchFlow = File(
      'lib/screens/game_screen/my_games_list/launch_flow.dart',
    ).readAsStringSync();
    final media = File(
      'lib/screens/game_screen/my_games_list/secondary_display.dart',
    ).readAsStringSync();
    final manager = File(
      'lib/services/game_launch_manager.dart',
    ).readAsStringSync();
    final launchService = File(
      'lib/services/game/game_launch_service.dart',
    ).readAsStringSync();
    final dartBridge = File(
      'packages/armsx2_internal_bridge/lib/armsx2_internal_bridge.dart',
    ).readAsStringSync();

    expect(launchFlow, contains('if (_isGameLaunching) return;'));
    expect(launchFlow, contains('await _stopVideoAndCleanup();'));
    expect(media, contains('Future<void> _stopVideoAndCleanup() async'));
    expect(media, contains('await _videoTransition'));
    expect(manager, contains("emulatorExe == 'ios_armsx2_internal'"));
    expect(manager, contains('Armsx2InternalBridge.sessionEvents.listen'));
    expect(launchService, contains("'ios_armsx2_internal'"));
    expect(dartBridge, contains("call.method != 'sessionEnded'"));
  });

  test('ARMSX2 process-lifetime Core performs a fresh JIT handshake on relaunch', () {
    final plugin = File(
      'packages/armsx2_internal_bridge/ios/Classes/Armsx2InternalBridgePlugin.mm',
    ).readAsStringSync();
    final jitBridge = File(
      'packages/armsx2_internal_bridge/ios/Classes/Armsx2JitBridgePlugin.mm',
    ).readAsStringSync();
    final launchService = File(
      'lib/services/game/game_launch_service.dart',
    ).readAsStringSync();

    final loadCore = plugin.indexOf('- (BOOL)loadCore:');
    final freshProof = plugin.indexOf(
      'ARMSX2JitConfirmCoreLoadHandoff()',
      loadCore,
    );
    final reuseReturn = plugin.indexOf(
      'if (coreAlreadyLoaded)',
      loadCore,
    );

    expect(loadCore, greaterThanOrEqualTo(0));
    expect(freshProof, greaterThan(loadCore));
    expect(reuseReturn, greaterThan(freshProof));
    expect(
      plugin,
      contains('Reusing process-lifetime Core after fresh JIT nonce proof.'),
    );
    expect(
      jitBridge,
      contains(
        'proofReady = !session.requiresCoreHandshake || session.coreLoadReady',
      ),
    );
    expect(
      jitBridge,
      contains(
        'ARMSX2 Core nonce handshake was not completed for this JIT transaction.',
      ),
    );
    expect(
      launchService,
      contains('Armsx2LibraryService.lastLaunchError?.trim()'),
    );
  });

  test('ARMSX2 falls back to interpreter when pairing, LocalDevVPN, or JIT is unavailable', () {
    final service = File(
      'lib/services/stikjit_armsx2_service.dart',
    ).readAsStringSync();
    final dartBridge = File(
      'packages/armsx2_internal_bridge/lib/armsx2_internal_bridge.dart',
    ).readAsStringSync();
    final plugin = File(
      'packages/armsx2_internal_bridge/ios/Classes/Armsx2InternalBridgePlugin.mm',
    ).readAsStringSync();
    final core = File(
      'packages/armsx2_internal_bridge/core/ARMSX2Core.mm',
    ).readAsStringSync();
    final abi = File(
      'packages/armsx2_internal_bridge/ios/Classes/ARMSX2CoreABI.h',
    ).readAsStringSync();
    final localization = File(
      'packages/armsx2_internal_bridge/ios/Classes/ARMSX2InGameLocalization.mm',
    ).readAsStringSync();

    // Launcher never blocks with a pairing modal dialog and forwards useJit.
    expect(service, isNot(contains('_ensurePairingFile')));
    expect(service, isNot(contains('PairingFileService.importFromPicker')));
    expect(service, contains('Reason: pairing_file_missing'));
    expect(service, contains('Reason: localdevvpn_unavailable'));
    expect(service, contains('Reason: jit_prepare_failed'));
    expect(service, contains('useJit: jitPrepared'));
    expect(dartBridge, contains('bool useJit = true'));
    expect(dartBridge, contains("'useJit': useJit"));

    // Bridge keeps iOS 26+ nonce proof and detach/validate when useJit==YES,
    // while skipping them and selecting NEO_ARMSX2_JIT_MODE_INTERPRETER when NO.
    expect(abi, contains('NEO_ARMSX2_JIT_MODE_REQUIRED 0u'));
    expect(abi, contains('NEO_ARMSX2_JIT_MODE_INTERPRETER 1u'));
    expect(abi, contains('uint32_t jit_mode;'));
    expect(plugin, contains('- (BOOL)loadCore:(BOOL)requireJitHandshake error:(NSString**)error'));
    expect(plugin, contains('if (requireJitHandshake)'));
    expect(plugin, contains('config.jit_mode = useJit ? NEO_ARMSX2_JIT_MODE_REQUIRED : NEO_ARMSX2_JIT_MODE_INTERPRETER'));
    expect(plugin, contains('if (useJit) {'));
    expect(plugin, contains('self.jitActive ? @"JIT" : @"INT"'));
    expect(plugin, contains('ARMSX2 ready (Interpreter).'));

    // Core avoids IsJITAvailable() when forcing interpreter so iOS 26
    // JIT-mode detection is not poisoned for subsequent JIT launches.
    expect(core, contains('DarwinMisc::iPSX2_FORCE_EE_INTERP = r.force_interpreter ? 1 : 0;'));
    expect(core, contains('if (!r.force_interpreter && !DarwinMisc::IsJITAvailable())'));
    expect(core, contains('EmuConfig.Cpu.Recompiler.EnableEE = false;'));
    expect(core, contains('EmuConfig.Cpu.Recompiler.EnableVU1 = false;'));
    expect(core, contains('EmuConfig.Cpu.Recompiler.EnableFastmem = false;'));
    expect(core, contains('DarwinMisc::iPSX2_FORCE_EE_INTERP = 0;'));

    // Interpreter status string is localized in all 11 non-English dictionaries.
    expect(
      RegExp(r'@"ARMSX2 ready \(Interpreter\)\.":').allMatches(localization).length,
      11,
    );
  });

  test('ARMSX2 in-game UI follows all 12 NeoStation locales', () {
    final dartBridge = File(
      'packages/armsx2_internal_bridge/lib/armsx2_internal_bridge.dart',
    ).readAsStringSync();
    final localization = File(
      'packages/armsx2_internal_bridge/ios/Classes/ARMSX2InGameLocalization.mm',
    ).readAsStringSync();
    final launcher = File(
      'lib/services/game/game_launch_service.dart',
    ).readAsStringSync();
    final library = File(
      'lib/services/armsx2_library_service.dart',
    ).readAsStringSync();
    final jitLauncher = File(
      'lib/services/stikjit_armsx2_service.dart',
    ).readAsStringSync();

    expect(dartBridge, contains("'uiLocale': uiLocale"));
    // The launch now snapshots the locale while context is mounted. Requiring
    // the retired inline read would reject that async-lifecycle correction.
    // Check the captured value's dataflow, including both forwarding services.
    final launch = launcher.indexOf(
      'await Armsx2LibraryService.launchGameByRomPath(',
    );
    expect(launch, greaterThanOrEqualTo(0));
    final arguments = launcher.substring(launch, launcher.indexOf(');', launch));
    final passedLocale = RegExp(
      r'uiLocale\s*:\s*([A-Za-z_][A-Za-z0-9_]*)\s*[,)]',
    ).firstMatch(arguments);
    expect(passedLocale, isNotNull);
    final identifier = passedLocale!.group(1)!;
    final captures = RegExp(
      'final\\s+${RegExp.escape(identifier)}\\s*=\\s*'
      r'Localizations\.localeOf\(context\)\.toLanguageTag\(\)\s*;',
    ).allMatches(launcher.substring(0, launch)).toList();
    expect(captures, isNotEmpty);
    final capture = captures.last;
    expect(capture.end, lessThan(launch));
    expect(
      launcher.lastIndexOf('if (!context.mounted)', capture.start),
      greaterThan(launcher.lastIndexOf('await ', capture.start)),
      reason: 'The locale capture must follow the mounted check after async work.',
    );
    expect(arguments, isNot(contains('Localizations.localeOf(context)')));
    expect(library, contains('_launchLinkedPhysicalRom(romPath, uiLocale: uiLocale)'));
    expect(library, contains('StikJitArmsx2Service.launch('));
    expect(library, contains('uiLocale: uiLocale'));
    expect(jitLauncher, contains('Armsx2InternalBridge.launch('));
    expect(jitLauncher, contains('uiLocale: uiLocale'));
    for (final locale in const [
      'de', 'es', 'pt', 'ru', 'zh', 'zh_Hant',
      'fr', 'it', 'id', 'ja', 'ko',
    ]) {
      expect(localization, contains('@"$locale": @{'), reason: locale);
    }
    expect(localization, contains('return english ?: @""'));
    expect(localization, contains('@"Graphics":'));
    expect(localization, contains('@"Graphics Hacks":'));
    expect(localization, contains('@"Touch Controls":'));
    expect(localization, contains('@"Save State":'));
    expect(localization, contains('@"Load State":'));
    expect(localization, contains('@"RetroAchievements error":'));
  });

  test('ARMSX2 BIOS boot and graphics hacks are wired through the host UI', () {
    final bridge = File(
      'packages/armsx2_internal_bridge/ios/Classes/Armsx2InternalBridgePlugin.mm',
    ).readAsStringSync();
    final menu = File(
      'packages/armsx2_internal_bridge/ios/Classes/Armsx2SessionMenu.mm',
    ).readAsStringSync();
    final service = File(
      'lib/services/stikjit_armsx2_service.dart',
    ).readAsStringSync();
    final actions = File(
      'lib/widgets/armsx2_internal_playlist_actions.dart',
    ).readAsStringSync();

    expect(bridge, contains('NEO_ARMSX2_BOOT_BIOS'));
    expect(bridge, contains('get_graphics_hacks_json'));
    expect(bridge, contains('set_graphics_hack'));
    expect(menu, contains('Hacks graphiques'));
    expect(menu, contains('Automatique (ARMSX2/GameDB)'));
    expect(service, contains('launchBios({String uiLocale = \'en\'})'));
    expect(actions, contains("'boot_bios'"));
    expect(actions, contains("_t('bootBios')"));
  });

  test('ARMSX2 suppresses native ImGui OSD and exposes unified overlay button & telemetry', () {
    final patch = File(
      'build-utils/armsx2/neostation-core.patch',
    ).readAsStringSync();
    final plugin = File(
      'packages/armsx2_internal_bridge/ios/Classes/Armsx2InternalBridgePlugin.mm',
    ).readAsStringSync();
    final core = File(
      'packages/armsx2_internal_bridge/core/ARMSX2Core.mm',
    ).readAsStringSync();
    final abi = File(
      'packages/armsx2_internal_bridge/ios/Classes/ARMSX2CoreABI.h',
    ).readAsStringSync();

    // Native PCSX2 ImGui overlays stay permanently suppressed; Metal Present pass
    // timestamp feeds DVFS calibration via NeoARMSX2GetLastPresentGPUTimeMs().
    expect(patch, contains('pcsx2/ImGui/ImGuiOverlays.cpp'));
    expect(patch, contains('GSConfig.OsdPerformancePos = OsdOverlayPos::None;'));
    expect(patch, contains('NeoARMSX2GetLastPresentGPUTimeMs'));
    expect(abi, contains('float target_fps;'));
    expect(abi, contains('float present_gpu_ms;'));
    expect(abi, contains('char disc_serial[32];'));
    expect(core, contains('NeoARMSX2GetLastPresentGPUTimeMs()'));
    expect(core, contains('g_perfmon.Get(GSPerfMon::RenderPasses)'));

    // Unified in-game overlay chrome: quick toggle button beside menu button,
    // REC indicator, foldable-safe HUD placement, targetFps/Hz/DVFS, telemetry.
    expect(plugin, contains('armsx2-performance-button'));
    expect(plugin, contains('chart.xyaxis.line'));
    expect(plugin, contains('recordingIndicator'));
    expect(plugin, contains('RBVideoRecordingStateDidChangeNotification'));
    expect(plugin, contains('RBGpuDvfsEstimator'));
    expect(plugin, contains('snap.targetFps'));
    expect(plugin, contains('snap.displayRefreshHz'));
    expect(plugin, contains('RBFoldableAvoidRect'));
    expect(plugin, contains('flutter.armsx2_show_hud_v1'));
    expect(plugin, contains('RBLiveTelemetryUpdateContext'));
    expect(plugin, contains('@"present_gpu_ms"'));
    expect(plugin, contains('@"render_passes"'));
  });

  test('ARMSX2 import menu exposes BIOS and games', () {
    final widget = File(
      'lib/widgets/armsx2_internal_playlist_actions.dart',
    ).readAsStringSync();

    expect(widget, contains("ValueKey('armsx2-internal-import-menu')"));
    expect(widget, contains("_t('importGames')"));
    expect(widget, contains("_t('importBios')"));
    expect(widget, contains('Armsx2InternalService.importGames()'));
    expect(widget, contains('Armsx2InternalService.importBios()'));
  });
}
