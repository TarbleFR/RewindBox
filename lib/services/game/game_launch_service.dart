import '../../l10n/melonx_transfer_locale.dart';
import '../../l10n/melonx_launch_access_locale.dart';
import '../../l10n/melonx_launch_failure_locale.dart';
import '../melonx_launch_diagnostics.dart';
import '../game_launch_manager.dart';
import 'dart:io';

import 'package:flutter_localization/flutter_localization.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/l10n/rpcs3_library_locale.dart';
import 'package:neostation/l10n/rpcs3_library_file_locale.dart';
import 'package:neostation/l10n/dolphin_import_locale.dart';
import 'package:neostation/l10n/libretro_locale.dart';
import 'package:neostation/l10n/console_manager_locale.dart';
import 'package:neostation/l10n/launch_prerequisite_locale.dart';
import 'package:neostation/l10n/melonx_locale.dart';
import 'package:neostation/services/melonx_internal_service.dart';
import 'package:path/path.dart' as path;
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:neostation/services/retroarch_library_service.dart';
import 'package:neostation/services/armsx2_library_service.dart';
import 'package:neostation/services/armsx2_folder_service.dart';
import 'package:neostation/services/rpcs3_library_service.dart';
import 'package:neostation/services/rpcs3_launch_service.dart';
import 'package:neostation/services/rpcs3_library_file_service.dart';
import 'package:neostation/widgets/rpcs3_library_file_install_dialog.dart';
import 'package:neostation/services/libretro_internal_service.dart';
import '../azahar_metal_internal_service.dart';
import '../beetle_metal_internal_service.dart';
import '../desmume_metal_internal_service.dart';
import '../mupen_metal_internal_service.dart';
import '../xenia_internal_service.dart';
import '../../l10n/xenia_locale.dart';
import '../hinoki_internal_service.dart';
import '../../l10n/hinoki_locale.dart';
import '../s2arm_internal_service.dart';
import '../pairing_file_service.dart';
import '../switch2_export_content.dart';
import '../../l10n/switch2_library_locale.dart';
import '../../widgets/custom_notification.dart';
import '../../widgets/s2arm_internal_playlist_actions.dart';
// DOLPHIN_ISOLATION_BEGIN: launcher_import
import '../dolphin_internal_v2_service.dart';
// DOLPHIN_ISOLATION_END: launcher_import
import 'package:neostation/services/launch_prerequisites.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/retired_ports_backup.dart';

import '../../models/game_model.dart';
import '../../models/system_model.dart';
import '../../models/emulator_model.dart';
import '../../models/core_emulator_model.dart';
import '../../repositories/emulator_repository.dart';
import '../../utils/emulator_loader.dart';
import '../config_service.dart';
import '../android_service.dart';
import '../launcher_service.dart';
import '../linux_emulator_discovery.dart';
import '../linux_host_process.dart';
import '../macos_application_service.dart';
import 'emulator_launch_diagnostics.dart';
import 'favorites_service.dart';
import 'game_session_manager.dart';
import '../frontend_media_gate.dart';
import '../emulator_memory_cleanup.dart';
import '../embedded_ios_session_status.dart';
import '../console_catalog.dart';
import '../embedded_engine_policy.dart';
import '../gamepad/gamepad_navigation_manager.dart';

/// Represents the result of a game launch attempt.
/// Represents the result of a game launch attempt.
class GameLaunchResult {
  /// Whether the launch was successful.
  final bool success;

  /// True when the user stopped the launch before anything ran (Build 554:
  /// a PS3 disc image they chose not to install into RPCS3). Not an error:
  /// callers clean up without showing one.
  final bool cancelled;

  /// Human-readable error message.
  final String? errorMessage;

  /// Technical details or raw error information for debugging.
  final String? errorDetails;

  GameLaunchResult.success()
    : success = true,
      cancelled = false,
      errorMessage = null,
      errorDetails = null;

  GameLaunchResult.failure(this.errorMessage, [this.errorDetails])
    : success = false,
      cancelled = false;

  GameLaunchResult.cancelled()
    : success = false,
      cancelled = true,
      errorMessage = null,
      errorDetails = null;
}

/// Executes game launches across all supported platforms and monitors the
/// launched emulator/game process.
///
/// Owns the platform-specific launch logic (RetroArch cores + standalone
/// emulators, Android + desktop), emulator/core resolution, RetroArch variant
/// resolution, and the process-liveness checks. Extracted verbatim from
/// [GameService], which now delegates its launch API here. Registers each
/// session via [GameSessionManager] and records plays via [FavoritesService].
class GameLaunchService {
  GameLaunchService._();

  static final _log = LoggerService.instance;

  /// Core logic for launching a game session across all supported platforms.
  ///
  /// Performs pre-launch validations (ROM existence, system config), resolves the
  /// optimal emulator/player, and initiates the execution process.
  static Future<GameLaunchResult> launchGame(
    BuildContext context,
    SystemModel system,
    GameModel game,
  ) async {
    if (Platform.isIOS && MelonxInternalService.nativeQuarantined) {
      // Before any launch, of any engine: what the last Switch session kept is
      // given back now if it can be, and only its native proof clears it.
      await MelonxInternalService.refreshSessionQuarantine();
      if (!context.mounted) return GameLaunchResult.failure('', '');
      final switchSystem = system.folderName.toLowerCase() == 'switch';
      if (MelonxInternalService.blocksLaunch(switchSystem: switchSystem)) {
        GameLaunchManager().markInitializationFailed(nativeStillActive: true);
        return GameLaunchResult.failure(MelonxLaunchFailureLocale.text(
            Localizations.localeOf(context), switchSystem ? 'quarantined' : 'switchRestartRequired'));
      }
      if (MelonxInternalService.donorRetained) {
        MelonxLaunchDiagnostics.record('memory', 'retainedOtherEngine', {
          'system': system.folderName,
          'diagnostic': 'MeloNX donated memory is still retained; this engine does not use it.',
        });
      }
    }
    final mediaOwner = Object();
    final stopMedia = FrontendMediaGate.instance.hold(mediaOwner);
    GameSessionManager.beginLaunchPending();
    try {
      await stopMedia;
      await FrontendMediaGate.instance.quiet;
      EmulatorMemoryCleanup.releaseFrontendCaches(stage: 'before_launch');
      if (!context.mounted) return GameLaunchResult.failure('', '');
      final memorySafe =
          await EmulatorMemoryCleanup.confirmPreLaunchMemorySafety(
            context,
            systemFolderName: system.folderName,
          );
      if (!memorySafe) return GameLaunchResult.cancelled();
      if (!context.mounted) return GameLaunchResult.failure('', '');
      final result = await _launchGameImpl(context, system, game);
      if (Platform.isIOS && system.folderName.toLowerCase() == 'switch' && !result.success) {
        GameLaunchManager().markInitializationFailed(nativeStillActive: MelonxInternalService.nativeQuarantined);
        MelonxLaunchDiagnostics.record('dispatch', 'failed', {
          'gamePath': game.romPath,
          'diagnostic': '${result.errorMessage ?? ""}\n${result.errorDetails ?? ""}',
        });
      }
      return result;
    } finally {
      GameSessionManager.clearLaunchPending();
      FrontendMediaGate.instance.release(mediaOwner);
    }
  }

  /// Refusal of a console whose embedded engine is switched off (Consoles
  /// tab or Settings › General, Build 448) when no external app can run it:
  /// translated, with the console in the technical detail.
  static GameLaunchResult _embeddedEngineOff(
    BuildContext context,
    SystemModel system, {
    String? technical,
  }) {
    final locale = Localizations.localeOf(context);
    final console =
        ConsoleCatalog.entryForSystem(system)?.name ??
        (system.realName.isNotEmpty ? system.realName : system.folderName);
    return GameLaunchResult.failure(
      ConsoleManagerLocale.format(
        locale,
        ConsoleManagerLocale.launchEngineOff,
        <String, Object?>{'console': console},
      ),
      technical ?? 'embedded engine off: ${system.folderName}',
    );
  }

  static Future<GameLaunchResult> _launchGameImpl(
    BuildContext context,
    SystemModel system,
    GameModel game,
  ) async {
    try {
      if (Platform.isAndroid && (system.folderName == 'android')) {
        if (game.romPath == null) {
          return GameLaunchResult.failure(
            AppLocale.packageNameMissing.getString(context),
          );
        }

        GameSessionManager.registerGameLaunch(system, game, 'android_app');
        await FavoritesService.recordGamePlayed(game);

        final success = await AndroidService.launchPackage(game.romPath!);
        if (!context.mounted) return GameLaunchResult.failure('', '');
        if (success) {
          return GameLaunchResult.success();
        } else {
          return GameLaunchResult.failure(
            AppLocale.failedToLaunchAndroidApp.getString(context),
            game.romPath,
          );
        }
      }

      // Switch never reaches an external emulator, generic URL or share sheet.
      // Old virtual rows are kept for their artwork/playtime, but are not files
      // that an embedded engine can open.
      if (Platform.isIOS && system.folderName.toLowerCase() == 'switch') {
        final locale = Localizations.localeOf(context);
        final source = game.romPath;
        if (source == null || MelonxInternalService.isRetiredLink(source)) {
          return GameLaunchResult.failure(
            MelonxLocale.forLocale(locale, 'reimport'),
          );
        }
        final allowed = await EmbeddedEnginePolicy.instance.allowsSystem(
          system,
        );
        if (!context.mounted) return GameLaunchResult.failure('', '');
        if (!allowed) return _embeddedEngineOff(context, system);
        final report = await MelonxInternalService.launch(
          gamePath: source,
          locale: locale.toLanguageTag(),
          context: context,
        );
        if (report['success'] == true) {
          GameSessionManager.registerGameLaunch(
            system,
            game,
            'ios_melonx_internal',
          );
          await FavoritesService.recordGamePlayed(game);
          return GameLaunchResult.success();
        }
        GameSessionManager.cancelGameLaunch();
        GameLaunchManager().markInitializationFailed(
          nativeStillActive: report['sessionActive'] == true,
        );
        final error = report['error']?.toString() ?? 'launchFailed';
        // "JIT could not be authorized" covered a VPN that is off, a pairing
        // file that was not chosen, an iOS that is too old and an
        // installation that can never run JIT: each has its own sentence.
        final diagnosticText =
            '${report['nativeStatus'] ?? ''} ${report['diagnostic'] ?? ''}';
        final isPostRouteJitHelper =
            error == 'jitUnavailable' &&
            report['stage']?.toString() == 'jitHelper' &&
            !diagnosticText.toLowerCase().contains(
              'localdevvpn_route_unavailable',
            );
        final prerequisite = error == 'jitPairingCancelled'
            ? LaunchPrerequisite.pairingFile
            : error == 'jitUnavailable'
            ? (isPostRouteJitHelper
                  ? LaunchPrerequisites.classifyPostRouteFailure(diagnosticText)
                  : LaunchPrerequisites.classifyText(diagnosticText))
            : null;
        final localized = report['requiresRestart'] == true
            ? MelonxLaunchFailureLocale.text(locale, 'quarantined')
            : prerequisite != null
            ? LaunchPrerequisiteLocale.textFor(
                LaunchPrerequisiteLocale.languageOf(locale),
                prerequisite.key,
              )
            : error == 'profileUnavailable' ||
                  report['diagnostic']?.toString().contains(
                        'profileUnavailable',
                      ) ==
                      true
            ? MelonxTransferLocale.forLocale(locale, 'profileUnavailable')
            : const {
                'memoryEntitlements',
                'entitlementCheckFailed',
                'libraryRestartRequired',
              }.contains(error)
            ? MelonxLaunchAccessLocale.text(locale, error)
            : error == 'runtimeUnavailable'
            ? MelonxLocale.forLocale(locale, 'unavailable')
            : MelonxLaunchFailureLocale.text(locale, error);
        return GameLaunchResult.failure(
          localized,
          MelonxLaunchDiagnostics.details(report),
        );
      }

      final isArmsx2VirtualRom =
          Platform.isIOS &&
          system.folderName.toLowerCase() == 'ps2' &&
          game.romPath != null &&
          Armsx2LibraryService.isVirtualLibraryPath(game.romPath!);

      final isRpcs3VirtualRom =
          Platform.isIOS &&
          system.folderName.toLowerCase() == 'ps3' &&
          game.romPath != null &&
          Rpcs3LibraryService.isVirtualLibraryPath(game.romPath!);

      // Build 557: a library-folder disc image RPCS3 has installed launches
      // by its title ID; its own file may have been deleted to free space.
      final isRpcs3InstalledFile =
          Platform.isIOS &&
          system.folderName.toLowerCase() == 'ps3' &&
          Rpcs3LibraryService.cachedGameForTitleId(
                Rpcs3LaunchService.normalizeTitleId(game.titleId),
              ) !=
              null;

      bool romExists = false;
      if (game.romPath != null) {
        if (isArmsx2VirtualRom || isRpcs3VirtualRom || isRpcs3InstalledFile) {
          // External iOS library imports are represented by direct-launch URLs
          // rather than filesystem paths. They remain launchable even when
          // NeoStation cannot see the underlying ROM file itself.
          romExists = true;
        } else if (Platform.isAndroid &&
            game.romPath!.startsWith('content://')) {
          romExists = true;
        } else {
          romExists = await File(game.romPath!).exists();
          if (!romExists && Platform.isIOS) {
            try {
              romExists = await RetroArchLibraryService.hasGameForRomPath(
                game.romPath!,
              );
            } catch (_) {
              // A missing/invalid TestFlight cache remains a normal not-found.
            }
          }
        }
      }
      if (!context.mounted) return GameLaunchResult.failure('', '');

      if (!romExists) {
        return GameLaunchResult.failure(
          AppLocale.romFileNotFound.getString(context),
          game.romPath ?? AppLocale.noData.getString(context),
        );
      }

      // DOLPHIN_ISOLATION_BEGIN: explicit_gc_wii_route
      // This is the only shared-router addition. It returns on both success and
      // failure, so a GameCube/Wii image can never fall through to RetroArch,
      // a DeepLink, a Shortcut or another emulator. Every other system skips
      // this block and continues through the byte-for-byte existing router.
      if (Platform.isIOS &&
          DolphinInternalV2Service.isDolphinSystem(system.folderName)) {
        // Build 448: the user switched Dolphin off for this console (or all
        // embedded engines). No external app runs GameCube/Wii games: say so.
        final dolphinAllowed =
            await EmbeddedEnginePolicy.instance.allowsSystem(system);
        if (!context.mounted) return GameLaunchResult.failure('', '');
        if (!dolphinAllowed) return _embeddedEngineOff(context, system);
        final gamePath = game.romPath;
        if (gamePath == null || gamePath.isEmpty) {
          return GameLaunchResult.failure(
            DolphinImportLocale.text(context, 'launchFailed'),
            system.folderName,
          );
        }
        final report = await DolphinInternalV2Service.launch(
          folderName: system.folderName,
          gamePath: gamePath,
          gameTitle: game.name,
        );
        if (!context.mounted) return GameLaunchResult.failure('', '');
        if (!report.ready) {
          // LocalDevVPN off, no pairing file, an installation without JIT…:
          // the sentence that says what to do; the stage, the runtime
          // message and the log stay in the technical details.
          final failureText =
              '${report.failedStage ?? ''} ${report.errorCode ?? ''} ${report.message}';
          final prerequisite = report.routeVerified
              ? LaunchPrerequisites.classifyPostRouteFailure(failureText)
              : LaunchPrerequisites.classifyText(failureText);
          return GameLaunchResult.failure(
            prerequisite != null
                ? LaunchPrerequisiteLocale.text(context, prerequisite.key)
                : DolphinImportLocale.text(context, 'launchFailed'),
            'Dolphin stage: ${report.failedStage ?? "unknown"}\n'
            'Runtime message: ${report.message}\n'
            'Log: ${report.logPath}',
          );
        }
        if (report.pairingFileSuspectedExpired && context.mounted) {
          AppNotification.showNotification(
            context,
            LaunchPrerequisiteLocale.text(
              context,
              LaunchPrerequisite.pairingFileExpired.key,
            ),
            type: NotificationType.info,
          );
        }
        GameSessionManager.registerGameLaunch(
          system,
          game,
          'ios_dolphin_internal',
        );
        await FavoritesService.recordGamePlayed(game);
        return GameLaunchResult.success();
      }
      // DOLPHIN_ISOLATION_END: explicit_gc_wii_route

      // XENIA_INTERNAL_BEGIN: explicit_xbox360_route
      // Xbox 360 games run only in the embedded XeniOS engine. This block
      // returns on success and failure alike: an Xbox 360 image never falls
      // through to RetroArch, a deep link or the share sheet, and a missing
      // engine or an iOS below 26 is said as such (docs/xenios-playlist.md).
      if (Platform.isIOS &&
          system.folderName.toLowerCase() ==
              XeniaInternalService.systemFolder) {
        final xeniaAllowed =
            await EmbeddedEnginePolicy.instance.allowsSystem(system);
        if (!context.mounted) return GameLaunchResult.failure('', '');
        if (!xeniaAllowed) return _embeddedEngineOff(context, system);
        final locale = Localizations.localeOf(context);
        final outcome = await XeniaInternalService.launch(
          romPath: game.romPath!,
          title: game.name,
          uiLocale: locale,
        );
        if (!context.mounted) return GameLaunchResult.failure('', '');
        if (!outcome.success) {
          const xeniaPrereqKeys = <String>{
            'pairingFileExpired',
            'localDevVpn',
            'developmentSignature',
            'iosVersion',
            'pairingFile',
            'jitHelper',
          };
          final prereqKey = xeniaPrereqKeys.contains(outcome.error)
              ? outcome.error
              : LaunchPrerequisites.classifyText(outcome.detail)?.key;
          return GameLaunchResult.failure(
            prereqKey != null
                ? LaunchPrerequisiteLocale.text(context, prereqKey)
                : XeniaLocale.forLocale(
                    locale,
                    XeniaLocale.launchErrorKey(outcome.error),
                  ),
            'XeniOS: ${outcome.error}\n${outcome.detail ?? ''}',
          );
        }
        GameSessionManager.registerGameLaunch(
          system,
          game,
          XeniaInternalService.sessionExecutable,
        );
        await FavoritesService.recordGamePlayed(game);
        return GameLaunchResult.success();
      }
      // XENIA_INTERNAL_END: explicit_xbox360_route

      // HINOKI_INTERNAL_BEGIN: explicit_vita_route
      // PS Vita games run only in the embedded Hinoki (Vita3K) engine on iOS.
      if (Platform.isIOS &&
          system.folderName.toLowerCase() ==
              HinokiInternalService.systemFolder) {
        final hinokiAllowed =
            await EmbeddedEnginePolicy.instance.allowsSystem(system);
        if (!context.mounted) return GameLaunchResult.failure('', '');
        if (!hinokiAllowed) return _embeddedEngineOff(context, system);
        final locale = Localizations.localeOf(context);
        final outcome = await HinokiInternalService.launch(
          romPath: game.romPath!,
          title: game.name,
          uiLocale: locale,
        );
        if (!context.mounted) return GameLaunchResult.failure('', '');
        if (!outcome.success) {
          return GameLaunchResult.failure(
            HinokiLocale.forLocale(locale, outcome.error ?? 'bootFailed'),
            'Hinoki: ${outcome.error}\n${outcome.detail ?? ''}',
          );
        }
        GameSessionManager.registerGameLaunch(
          system,
          game,
          HinokiInternalService.sessionExecutable,
        );
        await FavoritesService.recordGamePlayed(game);
        return GameLaunchResult.success();
      }
      // HINOKI_INTERNAL_END: explicit_vita_route

      // S2ARM_INTERNAL_BEGIN: explicit_switch2_route
      // Switch 2 games run only in the embedded S2Arm engine. This block
      // returns on success and failure alike: a Switch 2 export never falls
      // through to MeloNX, RetroArch, a deep link or the share sheet; a
      // missing engine is said as such (docs/s2arm-switch2-library.md).
      if (Platform.isIOS &&
          system.folderName.toLowerCase() ==
              S2ArmInternalService.systemFolder) {
        final runtime = await S2ArmInternalService.availability();
        if (!context.mounted) return GameLaunchResult.failure('', '');
        if (runtime.state == S2ArmRuntimeState.unsupportedDevice) {
          final locale = Localizations.localeOf(context);
          return GameLaunchResult.failure(
            s2armLaunchMessage(locale, 'unsupportedDevice'),
            'S2Arm: unsupportedDevice\n${runtime.detail ?? ''}',
          );
        }
        final s2armAllowed = await EmbeddedEnginePolicy.instance.allowsSystem(
          system,
        );
        if (!context.mounted) return GameLaunchResult.failure('', '');
        if (!s2armAllowed) return _embeddedEngineOff(context, system);
        final locale = Localizations.localeOf(context);
        final romPath = game.romPath;
        final exportFolder = romPath != null &&
                Switch2ExportContent.isLibraryEntry(romPath)
            ? Switch2ExportContent.exportFolder(romPath)
            : null;
        if (exportFolder == null) {
          return GameLaunchResult.failure(
            S2ArmInternalService.localizedError(locale, 'notExportFolder'),
            'S2Arm: notExportFolder\n${romPath ?? ''}',
          );
        }
        // The JIT pairing file the other JIT engines use (StikJIT store).
        final String pairingFilePath;
        if (await PairingFileService.hasStoredPairingFile()) {
          pairingFilePath = (await PairingFileService.storedFile()).path;
        } else {
          if (!context.mounted) return GameLaunchResult.failure('', '');
          return GameLaunchResult.failure(
            Switch2LibraryLocale.forLocale(locale, 'pairingRequired'),
            'S2Arm: pairingRequired\n',
          );
        }
        if (!context.mounted) return GameLaunchResult.failure('', '');
        final prepareProgress = ValueNotifier<S2ArmImportProgress?>(null);
        final launchTitle = Switch2ExportContent.resolvedTitle(
          Switch2ExportContent.entryPath(exportFolder),
          fallback: game.name,
          locale: locale,
        ) ?? 'Switch 2';
        final navigator = Navigator.of(context, rootNavigator: true);
        final prepareRoute = DialogRoute<void>(
          context: context,
          barrierDismissible: false,
          themes: InheritedTheme.capture(from: context, to: navigator.context),
          builder: (_) => S2ArmPrepareDialog(
            progress: prepareProgress,
            title: launchTitle,
          ),
        );
        S2ArmLaunchOutcome outcome;
        try {
          navigator.push<void>(prepareRoute);
          outcome = await S2ArmInternalService.launch(
            exportFolder,
            pairingFilePath: pairingFilePath,
            onPrepareProgress: (value) => prepareProgress.value = value,
            locale: locale,
            displayName: launchTitle,
          );
        } finally {
          if (prepareRoute.isActive) {
            (prepareRoute.navigator ?? navigator).removeRoute(prepareRoute);
          }
          prepareProgress.dispose();
        }
        if (!context.mounted) return GameLaunchResult.failure('', '');
        if (!outcome.success) {
          final prereq = outcome.error == 'jitUnavailable'
              ? LaunchPrerequisites.classifyPostRouteFailure(outcome.detail)
              : LaunchPrerequisites.classifyText(outcome.detail);
          return GameLaunchResult.failure(
            prereq != null
                ? LaunchPrerequisiteLocale.textFor(
                    LaunchPrerequisiteLocale.languageOf(locale),
                    prereq.key,
                  )
                : s2armLaunchMessage(locale, outcome.error),
            'S2Arm: ${outcome.error}\n${outcome.detail ?? ''}',
          );
        }
        GameSessionManager.registerGameLaunch(
          system,
          game,
          S2ArmInternalService.sessionExecutable,
        );
        await FavoritesService.recordGamePlayed(game);
        return GameLaunchResult.success();
      }
      // S2ARM_INTERNAL_END: explicit_switch2_route

      // The Ports playlist and its engines left NeoStation
      // (docs/ports-removal-2026-10-20.md). A game row kept while its
      // database copy waits never falls through to another emulator, a
      // RetroArch link or the share sheet; its file stays where it is.
      if (system.folderName.toLowerCase() ==
          RetiredPortsBackup.retiredFolderName) {
        return GameLaunchResult.failure(
          AppLocale.noEmulator.getString(context),
          'The Ports playlist is not part of this RewindBox build: '
          '${game.romPath ?? game.name}',
        );
      }

      // iOS: there's no equivalent of Android's "send an Intent with a file
      // to any installed app", and dart:io Process is unimplemented. What
      // *does* work — confirmed by hand on-device — is the standard iOS
      // share sheet: RetroArch (and other emulators) register themselves as
      // valid recipients for ROM files there. So instead of shelling out to
      // a separate process, hand the ROM off through UIActivityViewController
      // and let the user pick their emulator from the native share sheet.
      // This needs one extra tap the first few times; iOS promotes
      // frequently-used apps to the front of that list afterwards.
      if (Platform.isIOS) {
        final isPs3 = system.folderName.toLowerCase() == 'ps3';
        // Build 554: every PS3 row belongs to RPCS3. A disc image found in
        // the library folder (roms/ps3) has no title ID until RPCS3 installs
        // it, and used to fall through to the RetroArch route below, which
        // runs no PS3 game ("No persisted RetroArch export is available").
        if (isPs3 && game.romPath != null) {
          // Build 448: RPCS3 switched off; no external app runs PS3 games.
          final rpcs3Allowed =
              await EmbeddedEnginePolicy.instance.allowsSystem(system);
          if (!context.mounted) return GameLaunchResult.failure('', '');
          if (!rpcs3Allowed) return _embeddedEngineOff(context, system);
          var titleId = Rpcs3LaunchService.normalizeTitleId(game.titleId);
          if (!isRpcs3VirtualRom &&
              Rpcs3LibraryFileService.needsResolution(
                game.romPath,
                game.titleId,
              )) {
            final prepared = await prepareRpcs3LibraryFileForLaunch(
              context,
              game.romPath!,
            );
            if (!context.mounted) return GameLaunchResult.failure('', '');
            if (prepared == null) return GameLaunchResult.cancelled();
            final failure = prepared.failure;
            if (failure != null) {
              return GameLaunchResult.failure(
                Rpcs3LibraryFileLocale.failure(
                  Localizations.localeOf(context),
                  failure,
                ),
                prepared.details,
              );
            }
            titleId = prepared.titleId;
          }
          if (titleId == null) {
            return GameLaunchResult.failure(
              Rpcs3LibraryLocale.launchUnavailable(context),
              game.romPath,
            );
          }

          final launchLocale = Localizations.localeOf(context).toLanguageTag();
          GameSessionManager.registerGameLaunch(
            system,
            game,
            'ios_rpcs3_internal',
          );
          await FavoritesService.recordGamePlayed(game);
          final linkedGame = Rpcs3LibraryService.cachedGameForTitleId(titleId);
          final launched = await Rpcs3LaunchService.launchTitle(
            titleId,
            uiLocale: launchLocale,
            displayTitle: game.name,
            sourcePath: linkedGame?.sourcePath,
            sourceKind: linkedGame?.sourceKind,
          );
          if (launched) return GameLaunchResult.success();
          if (!context.mounted) return GameLaunchResult.failure('', '');
          final internalError = Rpcs3LaunchService.lastError?.trim();
          return GameLaunchResult.failure(
            internalError != null && internalError.isNotEmpty
                ? internalError
                : Rpcs3LibraryLocale.launchFailed(context),
            titleId,
          );
        }

        // AZAHAR_METAL_INTERNAL_BEGIN: embedded_n3ds_metal_route
        // Standalone Apple Metal 3.0 Nintendo 3DS engine (coexists alongside
        // Libretro Azahar, sharing Documents/Libretro/Saves/Azahar/Azahar).
        if (AzaharMetalInternalService.isNintendo3dsSystem(system) &&
            await EmbeddedEnginePolicy.instance.allowsSystem(system) &&
            await AzaharMetalInternalService.shouldLaunchMetalNative(system)) {
          final locale = Localizations.localeOf(context);
          final outcome = await AzaharMetalInternalService.launch(
            system: system,
            game: game,
            locale: locale,
          );
          if (!context.mounted) return GameLaunchResult.failure('', '');
          if (!outcome.success) {
            return GameLaunchResult.failure(
              outcome.errorMessage ?? 'Échec du démarrage Azahar Metal.',
              outcome.technicalDetails,
            );
          }
          if (outcome.jitPairingExpired && context.mounted) {
            AppNotification.showNotification(
              context,
              LaunchPrerequisiteLocale.text(
                context,
                LaunchPrerequisite.pairingFileExpired.key,
              ),
              type: NotificationType.info,
            );
          }
          GameSessionManager.registerGameLaunch(
            system,
            game,
            AzaharMetalInternalService.sessionExecutable,
          );
          await FavoritesService.recordGamePlayed(game);
          return GameLaunchResult.success();
        }
        // AZAHAR_METAL_INTERNAL_END: embedded_n3ds_metal_route

        // BEETLE_METAL_INTERNAL_BEGIN: embedded_ps1_metal_route
        // Standalone Apple Metal 3.0 PlayStation engine (coexists alongside
        // Libretro Beetle PSX HW Vulkan & SW, sharing canonical PS1 BIOS/Saves/States/HD packs).
        if (BeetleMetalInternalService.isPlayStation1System(system) &&
            await EmbeddedEnginePolicy.instance.allowsSystem(system) &&
            await BeetleMetalInternalService.shouldLaunchMetalNative(system)) {
          final locale = Localizations.localeOf(context);
          final outcome = await BeetleMetalInternalService.launch(
            system: system,
            game: game,
            locale: locale,
          );
          if (!context.mounted) return GameLaunchResult.failure('', '');
          if (!outcome.success) {
            return GameLaunchResult.failure(
              outcome.errorMessage ?? 'Échec du démarrage Beetle PSX Metal.',
              outcome.technicalDetails,
            );
          }
          if (outcome.jitPairingExpired && context.mounted) {
            AppNotification.showNotification(
              context,
              LaunchPrerequisiteLocale.text(
                context,
                LaunchPrerequisite.pairingFileExpired.key,
              ),
              type: NotificationType.info,
            );
          }
          GameSessionManager.registerGameLaunch(
            system,
            game,
            BeetleMetalInternalService.sessionExecutable,
          );
          await FavoritesService.recordGamePlayed(game);
          return GameLaunchResult.success();
        }
        // BEETLE_METAL_INTERNAL_END: embedded_ps1_metal_route

        // DESMUME_METAL_INTERNAL_BEGIN: embedded_nds_metal_route
        // Standalone Apple Metal 4 Nintendo DS engine (default for Nintendo DS;
        // coexists with Libretro DeSmuME backup sharing canonical DS saves/states/BIOS).
        if (DesmumeMetalInternalService.isNintendoDsSystem(system) &&
            await EmbeddedEnginePolicy.instance.allowsSystem(system) &&
            await DesmumeMetalInternalService.shouldLaunchMetalNative(system)) {
          final locale = Localizations.localeOf(context);
          final outcome = await DesmumeMetalInternalService.launch(
            system: system,
            game: game,
            locale: locale,
          );
          if (!context.mounted) return GameLaunchResult.failure('', '');
          if (!outcome.success) {
            return GameLaunchResult.failure(
              outcome.errorMessage ?? 'Échec du démarrage DeSmuME Metal 4.',
              outcome.technicalDetails,
            );
          }
          if (outcome.jitPairingExpired && context.mounted) {
            AppNotification.showNotification(
              context,
              LaunchPrerequisiteLocale.text(
                context,
                LaunchPrerequisite.pairingFileExpired.key,
              ),
              type: NotificationType.info,
            );
          }
          GameSessionManager.registerGameLaunch(
            system,
            game,
            DesmumeMetalInternalService.sessionExecutable,
          );
          await FavoritesService.recordGamePlayed(game);
          return GameLaunchResult.success();
        }
        // DESMUME_METAL_INTERNAL_END: embedded_nds_metal_route

        // MUPEN_METAL_INTERNAL_BEGIN: embedded_n64_metal_route
        // Standalone Apple Metal 4 Nintendo 64 engine (opt-in second choice;
        // default Nintendo 64 route uses Libretro Mupen64Plus-Next below, sharing canonical .srm saves).
        if (MupenMetalInternalService.isNintendo64System(system) &&
            await EmbeddedEnginePolicy.instance.allowsSystem(system) &&
            await MupenMetalInternalService.shouldLaunchMetalNative(system)) {
          final locale = Localizations.localeOf(context);
          final outcome = await MupenMetalInternalService.launch(
            system: system,
            game: game,
            locale: locale,
          );
          if (!context.mounted) return GameLaunchResult.failure('', '');
          if (!outcome.success) {
            return GameLaunchResult.failure(
              outcome.errorMessage ?? 'Échec du démarrage Mupen64Plus Metal 4.',
              outcome.technicalDetails,
            );
          }
          if (outcome.jitPairingExpired && context.mounted) {
            AppNotification.showNotification(
              context,
              LaunchPrerequisiteLocale.text(
                context,
                LaunchPrerequisite.pairingFileExpired.key,
              ),
              type: NotificationType.info,
            );
          }
          GameSessionManager.registerGameLaunch(
            system,
            game,
            MupenMetalInternalService.sessionExecutable,
          );
          await FavoritesService.recordGamePlayed(game);
          return GameLaunchResult.success();
        }
        // MUPEN_METAL_INTERNAL_END: embedded_n64_metal_route

        // LIBRETRO_INTERNAL_BEGIN: embedded_route
        // Systems whose libretro core ships with NeoStation run inside the
        // app, with no RetroArch deep link. A game switched to the RetroArch
        // app, or known only from RetroArch's exported library, keeps the
        // external route below. A failure here returns its real error and
        // never falls through to RetroArch.
        if (LibretroInternalService.handlesSystemModel(system)) {
          final locale = Localizations.localeOf(context);
          // Build 448: with the console's embedded engine switched off, its
          // games take the RetroArch app route below, like a game set to it.
          if (await EmbeddedEnginePolicy.instance.allowsSystem(system) &&
              await LibretroInternalService.shouldLaunchEmbedded(system, game)) {
            final outcome = await LibretroInternalService.launch(
              system: system,
              game: game,
              locale: locale,
            );
            if (!context.mounted) return GameLaunchResult.failure('', '');
            if (!outcome.success) {
              return GameLaunchResult.failure(
                LibretroLocale.launchError(locale, outcome.errorCode, outcome.messageFiles),
                outcome.technicalDetails,
              );
            }
            if (outcome.jitPairingExpired && context.mounted) {
              AppNotification.showNotification(
                context,
                LaunchPrerequisiteLocale.text(
                  context,
                  LaunchPrerequisite.pairingFileExpired.key,
                ),
                type: NotificationType.info,
              );
            }
            GameSessionManager.registerGameLaunch(
              system,
              game,
              'ios_libretro_internal',
            );
            await FavoritesService.recordGamePlayed(game);
            return GameLaunchResult.success();
          }
          if (!context.mounted) return GameLaunchResult.failure('', '');
        }
        // LIBRETRO_INTERNAL_END: embedded_route

        GameSessionManager.registerGameLaunch(
          system,
          game,
          'ios_direct_launch',
        );
        await FavoritesService.recordGamePlayed(game);
        // A handoff refused below ran no game: undo the registration, so the
        // frontend media barrier (previews, ambient music) is released at
        // once instead of at the next foreground return (Build 448).
        GameLaunchResult failExternal(GameLaunchResult result) {
          GameSessionManager.cancelGameLaunch();
          return result;
        }

        final embeddedAllowed =
            await EmbeddedEnginePolicy.instance.allowsSystem(system);
        if (!context.mounted) {
          return failExternal(GameLaunchResult.failure('', ''));
        }
        final launchLocale = Localizations.localeOf(context).toLanguageTag();
        final retroArchStandsIn =
            !embeddedAllowed &&
            (ConsoleCatalog.entryForSystem(system)?.retroArchFallback ?? false);

        // PS2: ownership comes from the dedicated ARMSX2 root bookmark. A
        // physical ROM below that root belongs to ARMSX2 and is launched there
        // before RetroArch. Restrict this branch to PS2 so identical filenames
        // on unrelated systems can never be captured accidentally.
        if (system.folderName.toLowerCase() == 'ps2') {
          final isArmsx2OwnedRom = Armsx2FolderService.ownsRomPath(
            game.romPath,
            ConfigService.linkedArmsx2FolderPath,
          );
          // Build 448: ARMSX2 switched off. Its own games have no external
          // route; the other PS2 games keep the RetroArch fallback below.
          if (!embeddedAllowed) {
            if (isArmsx2OwnedRom || isArmsx2VirtualRom) {
              if (!context.mounted) return failExternal(GameLaunchResult.failure('', ''));
              return failExternal(_embeddedEngineOff(context, system));
            }
          } else {
            try {
              final launched = await Armsx2LibraryService.launchGameByRomPath(
                game.romPath!,
                uiLocale: launchLocale,
              );
              if (launched) {
                // Override the generic iOS handoff identity before
                // GameLaunchManager starts monitoring. ARMSX2 is an in-process
                // native session, not an external process to poll.
                GameSessionManager.registerGameLaunch(
                  system,
                  game,
                  'ios_armsx2_internal',
                );
                return GameLaunchResult.success();
              }
            } catch (e) {
              _log.e('ARMSX2 launch failed for ${game.romPath}: $e');
            }

            // An ARMSX2-owned path must never be reinterpreted as a RetroArch
            // game. This is the hard ownership boundary between both bookmarks.
            if (isArmsx2OwnedRom || isArmsx2VirtualRom) {
              final nativeError = Armsx2LibraryService.lastLaunchError?.trim();
              if (!context.mounted) return failExternal(GameLaunchResult.failure('', ''));
              final launchLocaleNow = Localizations.localeOf(context);
              // What is missing and what to do (no BIOS, LocalDevVPN off, no
              // pairing file, …) when the launch stopped for a known reason;
              // the technical text stays in the details.
              final prerequisite = Armsx2LibraryService.lastLaunchPrerequisite(
                LaunchPrerequisiteLocale.languageOf(launchLocaleNow),
              );
              return failExternal(GameLaunchResult.failure(
                prerequisite ??
                    ConsoleManagerLocale.forLocale(
                      launchLocaleNow,
                      ConsoleManagerLocale.launchArmsx2Failed,
                    ),
                nativeError != null && nativeError.isNotEmpty
                    ? nativeError
                    : game.romPath,
              ));
            }
          }
        }

        // Genuine one-tap launch via RetroArch's synced library and
        // retroarch://game/<filename>. This remains the general iOS direct
        // launch path for systems RetroArch knows about, and the fallback for
        // PS2 games that are not owned by the linked ARMSX2 root.
        // Build 448: when RetroArch stands in for a switched-off embedded
        // engine, its failure says why the game did not run in NeoStation.
        String retroArchFailure() {
          if (!retroArchStandsIn) {
            return AppLocale.failedToLaunchRetroArch.getString(context);
          }
          final entry = ConsoleCatalog.entryForSystem(system);
          return ConsoleManagerLocale.format(
            Localizations.localeOf(context),
            ConsoleManagerLocale.launchEngineOffRetroArch,
            <String, Object?>{'console': entry?.name ?? system.folderName},
          );
        }

        try {
          final attempt = await RetroArchLibraryService.launchGameWithDiagnostics(
            game.romPath!,
          );
          if (attempt.accepted) return GameLaunchResult.success();
          if (!context.mounted) return failExternal(GameLaunchResult.failure('', ''));
          return failExternal(GameLaunchResult.failure(
            retroArchFailure(),
            attempt.details,
          ));
        } catch (e) {
          _log.e('RetroArch launch preparation failed: $e');
          if (!context.mounted) return failExternal(GameLaunchResult.failure('', ''));
          return failExternal(GameLaunchResult.failure(
            retroArchFailure(),
            'stage=preparationError\nerror=$e',
          ));
        }
      }

      final configFileName = '${system.folderName}.json';
      final bool configLoaded = await LauncherService.instance.loadSystemConfig(
        configFileName,
      );

      // Resolved once and threaded through every fallback below. `isExplicit`
      // distinguishes a choice the user actually made (a per-game override, or a
      // system default they set) from one we guessed for them — only the former
      // is worth failing the launch over.
      String? preferredPlayerId = game.emulatorName;
      bool isExplicitChoice = preferredPlayerId != null;
      String source = isExplicitChoice ? 'per-game override' : 'none';

      if (preferredPlayerId == null && system.id != null) {
        final userDefault =
            await EmulatorRepository.getUserDefaultEmulatorForSystem(
              system.id!,
            );
        if (userDefault != null) {
          preferredPlayerId = userDefault.uniqueId;
          isExplicitChoice = true;
          source = 'system default (user-selected)';
        } else {
          final defaultEmu = await _resolveDefaultInstalledEmulator(system);
          if (defaultEmu != null) {
            preferredPlayerId = defaultEmu.uniqueId;
            source = 'auto-resolved default';
          }
        }
      }

      // Emulator selection has been the source of repeated, hard-to-reproduce
      // reports ("I picked melonDS, RetroArch launched"). One tagged line per
      // launch makes the decision auditable from a user's logcat without any
      // debug build or flag.
      _log.i(
        '[EmuSel] ${system.folderName}/${game.romname}: '
        'emulator=${preferredPlayerId ?? "<none>"} source=$source '
        'explicit=$isExplicitChoice configLoaded=$configLoaded',
      );
      if (system.id != null) {
        await _logSystemEmulatorState(system);
      }

      if (configLoaded) {
        final launchCmd = LauncherService.instance.getLaunchCommand(
          system,
          game,
          preferredPlayerId,
        );

        if (launchCmd.isNotEmpty) {
          if (Platform.isAndroid &&
              launchCmd.containsKey('package') &&
              launchCmd.containsKey('activity')) {
            const platform = MethodChannel('com.neogamelab.neostation/game');

            // Cleanup + real failure surfaced to the user. A failure in this
            // branch means the user's *chosen* emulator (resolved from its JSON
            // config) was actually attempted and could not launch — surface it
            // instead of falling through to the generic standalone fallback
            // below, which would launch a *different* emulator and mask the
            // misconfiguration.
            Future<GameLaunchResult> failLaunch() async {
              GamepadNavigationManager.reactivate();
              await platform.invokeMethod('setGamepadBlock', {'block': false});
              if (!context.mounted) return GameLaunchResult.failure('', '');
              return GameLaunchResult.failure(
                AppLocale.launchFailed.getString(context),
                AppLocale.error.getString(context),
              );
            }

            try {
              GamepadNavigationManager.reactivate();
              await platform.invokeMethod('setGamepadBlock', {'block': true});

              final activityName = launchCmd['activity'];
              final action = launchCmd['action'];
              final category = launchCmd['category'];
              final data = launchCmd['data'];
              final type = launchCmd['type'];

              final List<Map<String, dynamic>> extrasList = [];

              if (launchCmd.containsKey('extras') &&
                  launchCmd['extras'] is List) {
                for (final item in launchCmd['extras'] as List) {
                  if (item is Map) {
                    extrasList.add(Map<String, dynamic>.from(item));
                  }
                }
              } else {
                final argsStr = launchCmd['args']?.toString() ?? '';
                if (argsStr.isNotEmpty) {
                  final extrasMap = _parseArgsToExtras(argsStr);
                  extrasMap.forEach((k, v) {
                    String type = 'string';
                    if (v is int) type = 'int';
                    if (v is bool) type = 'bool';
                    extrasList.add({'key': k, 'value': v, 'type': type});
                  });
                }
              }

              final packageName = await _resolveRetroArchVariant(
                launchCmd['package'].toString(),
                extrasList,
                system,
              );

              final result = await platform
                  .invokeMethod('launchGenericIntent', {
                    'package': packageName,
                    'activity': activityName,
                    'action': action,
                    'category': category,
                    'data': data,
                    'type': type,
                    'extras': extrasList,
                    'activity_flags': launchCmd['activity_flags'] != null
                        ? List<String>.from(launchCmd['activity_flags'] as List)
                        : <String>[],
                    'keep_saf_uri': launchCmd['keep_saf_uri'] == true,
                  });

              if (result == true) {
                GameSessionManager.registerGameLaunch(system, game);
                await FavoritesService.recordGamePlayed(game);
                return GameLaunchResult.success();
              }
              return await failLaunch();
            } catch (e) {
              _log.e('JSON Launch Error: $e');
              return await failLaunch();
            }
          }

          if ((Platform.isWindows || Platform.isLinux || Platform.isMacOS) &&
              launchCmd.containsKey('executable')) {
            if (!context.mounted) return GameLaunchResult.failure('', '');
            return await _launchGameDesktopFromConfig(
              context,
              launchCmd,
              system,
              game,
            );
          }
        }
      }

      _log.i(
        '[EmuSel] JSON launch path did not handle '
        '${preferredPlayerId ?? "<none>"}; trying standalone fallback',
      );

      final standaloneEmulator = await _getStandaloneEmulatorForSystem(
        system,
        preferredUniqueId: preferredPlayerId,
      );
      if (!context.mounted) return GameLaunchResult.failure('', '');

      if (standaloneEmulator != null) {
        _log.i(
          '[EmuSel] route=standalone '
          'emulator=${standaloneEmulator['unique_identifier']} '
          '(${standaloneEmulator['name']})',
        );
        if (Platform.isAndroid) {
          return await _launchStandaloneAndroid(
            context,
            system,
            game,
            standaloneEmulator,
          );
        } else if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
          return await _launchStandaloneDesktop(
            context,
            system,
            game,
            standaloneEmulator,
          );
        } else {
          return GameLaunchResult.failure(
            AppLocale.platformNotSupported.getString(context),
            Platform.operatingSystem,
          );
        }
      }

      final coreName = await _getCoreForSystem(
        system,
        preferredUniqueId: preferredPlayerId,
      );
      if (!context.mounted) return GameLaunchResult.failure('', '');

      if (coreName == null) {
        return GameLaunchResult.failure(
          AppLocale.coreNotConfigured.getString(context),
          'No core found for system ${system.folderName}',
        );
      }

      // Every route above declined to launch the emulator the user actually
      // picked, and the only thing left is a core we chose for them. Launching
      // it would silently substitute a *different* emulator — the exact failure
      // that made a deliberate melonDS/standalone selection boot a RetroArch
      // core. Surface the misconfiguration by name instead.
      _log.i('[EmuSel] route=core core=$coreName');

      final bool substitutesUserChoice =
          isExplicitChoice &&
          preferredPlayerId != null &&
          !await _emulatorProvidesCore(system, preferredPlayerId, coreName);
      if (!context.mounted) return GameLaunchResult.failure('', '');

      if (substitutesUserChoice) {
        _log.e(
          'Refusing to substitute a fallback core for the user-selected '
          'emulator "$preferredPlayerId" on ${system.folderName}',
        );
        return GameLaunchResult.failure(
          AppLocale.emulatorNotConfigured.getString(context),
          'The selected emulator "$preferredPlayerId" could not be launched '
          'for ${system.folderName}. Re-select it in the system or per-game '
          'emulator settings, or check that it is installed.',
        );
      }

      if (Platform.isAndroid) {
        return await _launchGameAndroid(context, system, game, coreName);
      } else if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
        return await _launchGameDesktop(context, system, game, coreName);
      } else {
        _log.e('Platform not supported: ${Platform.operatingSystem}');
        return GameLaunchResult.failure(
          AppLocale.platformNotSupported.getString(context),
          Platform.operatingSystem,
        );
      }
    } catch (e) {
      _log.e('Error launching the game: $e');
      GamepadNavigationManager.reactivate();
      if (Platform.isAndroid) {
        const platform = MethodChannel('com.neogamelab.neostation/game');
        await platform.invokeMethod('setGamepadBlock', {'block': false});
      }
      if (!context.mounted) return GameLaunchResult.failure('', '');
      return GameLaunchResult.failure(
        AppLocale.anErrorOccurred.getString(context),
        e.toString(),
      );
    }
  }

  /// Internal logic for launching RetroArch cores on Android.
  static Future<GameLaunchResult> _launchGameAndroid(
    BuildContext context,
    SystemModel system,
    GameModel game,
    String coreName,
  ) async {
    try {
      // Installed variants only. The database lists every RetroArch package
      // that exists (com.retroarch, .ra32, .aarch64), so taking `.first` of the
      // raw list addressed the intent to whichever one the seed happened to
      // return — routinely one the user does not have, which fails with no
      // explanation the user can act on.
      final packages =
          await EmulatorRepository.getInstalledAndroidRetroArchPackages();

      if (packages.isNotEmpty) {
        try {
          final defaultEmu =
              await EmulatorRepository.getDefaultEmulatorForSystem(system.id!);
          final specificPackage = defaultEmu?.androidPackageName;
          if (specificPackage != null && specificPackage.isNotEmpty) {
            // Promote the configured variant only if it is really present.
            // `is_default` is stale whenever variant alignment has been skipped,
            // and an absent package must never outrank an installed one.
            if (packages.contains(specificPackage)) {
              _log.i(
                'Android: Using configured RetroArch package: $specificPackage',
              );
              packages.remove(specificPackage);
              packages.insert(0, specificPackage);
            } else {
              _log.w(
                'Android: Configured RetroArch package "$specificPackage" is '
                'not installed; falling back to ${packages.first}',
              );
            }
          }
        } catch (e) {
          _log.e('Error getting default emulator package: $e');
        }
      }

      const platform = MethodChannel('com.neogamelab.neostation/game');
      GamepadNavigationManager.reactivate();
      await platform.invokeMethod('setGamepadBlock', {'block': true});

      String packageName = 'com.retroarch.aarch64';
      if (packages.isNotEmpty) {
        packageName = packages.first;
      }

      final activityName =
          'com.retroarch.browser.retroactivity.RetroActivityFuture';

      final result = await platform.invokeMethod('launchGenericIntent', {
        'package': packageName,
        'activity': activityName,
        'action': 'android.intent.action.MAIN',
        'category': 'android.intent.category.LAUNCHER',
        'extras': [
          {
            'key': 'ROM',
            'value': (game.romPath?.startsWith('content://') == true)
                ? 'neostation-realpath:${game.romPath}'
                : game.romPath ?? '',
            'type': 'string',
          },
          {'key': 'LIBRETRO', 'value': coreName, 'type': 'string'},
        ],
      });

      if (result == true) {
        await FavoritesService.recordGamePlayed(game);
        GameSessionManager.registerGameLaunch(system, game);
        return GameLaunchResult.success();
      } else {
        GamepadNavigationManager.reactivate();
        const platform = MethodChannel('com.neogamelab.neostation/game');
        await platform.invokeMethod('setGamepadBlock', {'block': false});
        if (!context.mounted) return GameLaunchResult.failure('', '');
        return GameLaunchResult.failure(
          AppLocale.launchFailed.getString(context),
          'RetroArch returned false',
        );
      }
    } catch (e) {
      GamepadNavigationManager.reactivate();
      const platform = MethodChannel('com.neogamelab.neostation/game');
      await platform.invokeMethod('setGamepadBlock', {'block': false});
      if (!context.mounted) return GameLaunchResult.failure('', '');

      if (e is PlatformException) {
        if (e.code == "CORE_NOT_FOUND") {
          return GameLaunchResult.failure(
            AppLocale.coreNotInstalled
                .getString(context)
                .replaceFirst('{name}', coreName),
            'Please install the core from RetroArch\'s Online Updater',
          );
        } else {
          return GameLaunchResult.failure(
            e.message ?? AppLocale.error.getString(context),
            e.details?.toString(),
          );
        }
      } else {
        _log.e('Error en MethodChannel: $e');
        return GameLaunchResult.failure(
          AppLocale.launchFailed.getString(context),
          e.toString(),
        );
      }
    }
  }

  /// Internal logic for launching RetroArch cores on Desktop.
  static Future<GameLaunchResult> _launchGameDesktop(
    BuildContext context,
    SystemModel system,
    GameModel game,
    String coreName,
  ) async {
    try {
      final detectedEmulators =
          await EmulatorRepository.getUserDetectedEmulators();
      var retroArch = detectedEmulators['RetroArch'];

      // On Linux a database entry is not required to find RetroArch: it ships
      // as a Flatpak or behind an EmuDeck launcher script, both of which live
      // at well-known paths. Discovery runs when there is no configured path or
      // the configured one has gone stale, so a working install is not reported
      // as "not detected" just because the user never opened the file picker.
      if (Platform.isLinux &&
          (retroArch == null || !await File(retroArch.path).exists())) {
        final discovered = await LinuxEmulatorDiscovery.resolveExecutable(
          executable: 'retroarch',
          flatpakId: 'org.libretro.RetroArch',
          emudeckLauncher: 'retroarch.sh',
        );
        if (discovered != null) {
          _log.i('Discovered RetroArch on Linux at $discovered');
          retroArch =
              (retroArch ??
                      const EmulatorModel(
                        name: 'RetroArch',
                        path: '',
                        detected: false,
                      ))
                  .copyWith(path: discovered, detected: true);
        }
      }

      if (!context.mounted) return GameLaunchResult.failure('', '');
      if (retroArch == null) {
        return GameLaunchResult.failure(
          AppLocale.retroArchNotFound.getString(context),
          'RetroArch is not detected on your system. Please install RetroArch.',
        );
      }

      bool raExists = false;
      if (Platform.isMacOS && retroArch.path.endsWith('.app')) {
        raExists = await Directory(retroArch.path).exists();
      } else {
        raExists = await File(retroArch.path).exists();
      }
      if (!context.mounted) return GameLaunchResult.failure('', '');

      if (!raExists) {
        _log.e(
          'RetroArch does not exist at the specified path: ${retroArch.path}',
        );
        return GameLaunchResult.failure(
          AppLocale.retroArchExecutableNotFound.getString(context),
          'Path: ${retroArch.path}',
        );
      }

      final coresPath = await _getRetroArchCoresDirectory(retroArch);
      final coresDirectory = Directory(coresPath);
      if (!await coresDirectory.exists()) {
        if (!context.mounted) return GameLaunchResult.failure('', '');
        _log.e('The cores directory does not exist: $coresPath');
        return GameLaunchResult.failure(
          AppLocale.coresDirectoryNotFound.getString(context),
          'Path: $coresPath',
        );
      }

      final coreFullPath = await _getCoreFullPath(coreName);
      if (!context.mounted) return GameLaunchResult.failure('', '');
      if (coreFullPath == null) {
        return GameLaunchResult.failure(
          AppLocale.coreNotFound.getString(context),
          'Could not locate core: $coreName',
        );
      }

      final coreFile = File(coreFullPath);
      if (!await coreFile.exists()) {
        if (!context.mounted) return GameLaunchResult.failure('', '');
        return GameLaunchResult.failure(
          AppLocale.coreFileNotFound.getString(context),
          'Path: $coreFullPath',
        );
      }

      Process process;
      String executable = retroArch.path;
      List<String> args;

      if (Platform.isMacOS) {
        if (executable.endsWith('.app')) {
          executable = path.join(executable, 'Contents', 'MacOS', 'RetroArch');
        }

        args = ['-L', coreFullPath, game.romPath!];
        final env = Map<String, String>.from(Platform.environment);
        env['HOME'] = ConfigService.getRealHomePath();

        process = await Process.start(executable, args, environment: env);
      } else {
        args = ['-f', '-L', coreFullPath, game.romPath!];

        process = await LinuxHostProcess.start(executable, args);
      }

      final diagnostics = EmulatorLaunchDiagnostics.attach(
        process,
        executable,
        args,
      );

      GamepadNavigationManager.deactivateAll();

      process.exitCode
          .then((exitCode) async {
            _log.i('RetroArch exited with code: $exitCode');
            diagnostics.reportExit(exitCode);
            await Future.delayed(Duration(seconds: 2));
            bool stillRunning = await _isDefaultEmulatorRunning();

            if (!stillRunning &&
                (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
              GameSessionManager.endGameSession();
            }
          })
          .catchError((error) {
            _log.e('Error monitoring RetroArch: $error');
            if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
              GameSessionManager.endGameSession();
            }
          });

      await FavoritesService.recordGamePlayed(game);
      GameSessionManager.registerGameLaunch(system, game);

      return GameLaunchResult.success();
    } catch (e) {
      _log.e('Error launching game on ${Platform.operatingSystem}: $e');
      GamepadNavigationManager.reactivate();
      if (!context.mounted) return GameLaunchResult.failure('', '');
      return GameLaunchResult.failure(
        AppLocale.failedToLaunchRetroArch.getString(context),
        e.toString(),
      );
    }
  }

  /// Internal logic for launching games using a custom JSON configuration profile.
  static Future<GameLaunchResult> _launchGameDesktopFromConfig(
    BuildContext context,
    Map<String, dynamic> launchCmd,
    SystemModel system,
    GameModel game,
  ) async {
    try {
      String executable = launchCmd['executable'].toString();

      if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
        final detected = await EmulatorRepository.getUserDetectedEmulators();

        if (executable.toLowerCase().contains('retroarch')) {
          final ra = detected['RetroArch'];
          if (ra != null && ra.path.isNotEmpty) {
            if (executable != ra.path) {
              _log.i(
                'Resolving RetroArch executable from "$executable" to user-configured path: ${ra.path}',
              );
            }
            executable = ra.path;
          }
        } else if (!await File(executable).exists()) {
          String? resolvedPath;
          final uniqueId = launchCmd['unique_id']?.toString();
          if (uniqueId != null) {
            for (final emu in detected.values) {
              if (emu.uniqueId == uniqueId &&
                  emu.detected &&
                  emu.path.isNotEmpty) {
                resolvedPath = emu.path;
                break;
              }
            }
          }

          if (resolvedPath == null) {
            final playerName = launchCmd['player_name']?.toString();
            if (playerName != null) {
              final emu = detected[playerName];
              if (emu != null && emu.detected && emu.path.isNotEmpty) {
                resolvedPath = emu.path;
              }
            }
          }

          if (resolvedPath != null) {
            executable = resolvedPath;
          }
        }

        if (Platform.isMacOS) {
          final resolvedExecutable =
              await MacOsApplicationService.resolveExecutable(
                executable,
                applicationName: launchCmd['player_name']?.toString(),
                bundleIdentifierHint: launchCmd['unique_id']?.toString(),
                homePath: ConfigService.getRealHomePath(),
              );
          if (resolvedExecutable != null && resolvedExecutable != executable) {
            _log.i(
              'Resolving macOS application "$executable" to executable: '
              '$resolvedExecutable',
            );
            executable = resolvedExecutable;
          }
        }
      }

      // Last resort on Linux: nothing the database knows about resolved to a
      // real file. Emulators there are Flatpaks, EmuDeck launcher scripts or
      // AppImages rather than binaries sitting next to the frontend, so the
      // bare `executable` from the systems JSON ("retroarch", "dolphin") never
      // exists as written and every launch failed until the user hunted the
      // real path down in a file picker. Only runs when the configured path is
      // already broken, so an explicit user choice is never overridden.
      if (Platform.isLinux && !await File(executable).exists()) {
        final discovered = await LinuxEmulatorDiscovery.resolveExecutable(
          executable: executable,
          flatpakId: launchCmd['flatpak']?.toString(),
          emudeckLauncher: launchCmd['emudeck_launcher']?.toString(),
        );
        if (discovered != null) {
          _log.i(
            'Resolved "$executable" to $discovered via Linux emulator discovery',
          );
          executable = discovered;
        }
      }

      if ((Platform.isWindows || Platform.isLinux || Platform.isMacOS) &&
          !await File(executable).exists()) {
        if (!context.mounted) return GameLaunchResult.failure('', '');
        _log.e('Final check failed: $executable not found');
        return GameLaunchResult.failure(
          AppLocale.executableNotFound.getString(context),
          'Could not find the emulator or game executable at:\n$executable\n\nPlease check your System Settings or Emulator Configuration.',
        );
      }

      final argsStr = launchCmd['args']?.toString() ?? '';
      var args = LauncherService.splitArgs(argsStr);

      // The systems JSON names cores by filename alone (`-L snes9x_libretro.so`),
      // which RetroArch resolves against the working directory — ours, not its
      // own. macOS already rewrote these to absolute paths; Linux did not, and
      // there the cores are further away than anywhere a relative lookup could
      // reach (a Flatpak keeps them under ~/.var, a distro under /usr/lib).
      if (Platform.isLinux &&
          executable.toLowerCase().contains('retroarch') &&
          args.contains('-L')) {
        final coresDir = await LinuxEmulatorDiscovery.resolveRetroArchCoresDir(
          executable,
        );
        if (coresDir != null) {
          args = await _absolutizeRetroArchCore(args, coresDir);
        } else {
          _log.w(
            'No RetroArch cores directory found for $executable; passing the '
            'core name through unchanged',
          );
        }
      }

      final env = Map<String, String>.from(Platform.environment);
      if (Platform.isMacOS) {
        env['HOME'] = ConfigService.getRealHomePath();
      }

      final process = await LinuxHostProcess.start(
        executable,
        args,
        environment: env,
      );

      final diagnostics = EmulatorLaunchDiagnostics.attach(
        process,
        executable,
        args,
      );

      GamepadNavigationManager.deactivateAll();

      process.exitCode
          .then((exitCode) async {
            _log.i('Process exited with code: $exitCode');
            diagnostics.reportExit(exitCode);
            await Future.delayed(Duration(seconds: 2));
            bool stillRunning = false;
            if (GameSessionManager.launchedEmulatorExe != null) {
              stillRunning = await _isProcessRunning(
                GameSessionManager.launchedEmulatorExe!,
              );
            }

            if (!stillRunning &&
                (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
              GameSessionManager.endGameSession();
            }
          })
          .catchError((err) {
            if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
              GameSessionManager.endGameSession();
            }
          });

      await FavoritesService.recordGamePlayed(game);

      String? launchedExeName;
      if (!executable.toLowerCase().contains('retroarch')) {
        launchedExeName = path.basename(executable);
      }

      GameSessionManager.registerGameLaunch(system, game, launchedExeName);

      return GameLaunchResult.success();
    } catch (e) {
      _log.e('Error launching via config: $e');
      GamepadNavigationManager.reactivate();
      if (!context.mounted) return GameLaunchResult.failure('', '');
      return GameLaunchResult.failure(
        AppLocale.launchFailed.getString(context),
        e.toString(),
      );
    }
  }

  /// Resolves which emulator to auto-select when a game has no per-game
  /// override.
  ///
  /// [EmulatorRepository.getDefaultEmulatorForSystem] returns the *configured*
  /// default, which for many systems is a RetroArch core flagged `is_default`.
  /// That core is frequently not actually installed (the RetroArch app is
  /// present but the specific libretro core isn't), so auto-selecting it yields
  /// a generic "Launch error" on a normal launch (issue #192). We therefore
  /// prefer an installed standalone emulator over a RetroArch-core auto-default
  /// so normal launches work out of the box — matching the manual workaround
  /// users otherwise perform on every game.
  ///
  /// Precedence:
  ///   1. An explicit user default (`is_user_default`) is always honored,
  ///      installed or not — it's a deliberate choice.
  ///   2. Otherwise prefer any positively-installed standalone for the system.
  ///   3. Otherwise the configured default if it looks installed, else any
  ///      installed emulator, else the configured default unchanged (so behavior
  ///      is identical to before when nothing is installed).
  ///
  /// Known, irreducible limitation: a RetroArch core's real install state
  /// cannot be verified on a stock device. Its `.so` lives in RetroArch's
  /// private `0700` data dir, unreadable from our sandbox, and neostation must
  /// never assume/require root — so `isCoreInstalled` fails OPEN (unknown →
  /// treated as installed). Consequently, on a system that has ONLY an
  /// uninstalled RetroArch core and no installed standalone, step 3 can still
  /// return that core and the launch will fail. Step 2 (prefer an installed
  /// standalone) minimizes this but cannot eliminate it without root or an
  /// install-state API RetroArch does not expose.
  static Future<CoreEmulatorModel?> _resolveDefaultInstalledEmulator(
    SystemModel system,
  ) async {
    // 1. Explicit user choice wins outright.
    final userDefault =
        await EmulatorRepository.getUserDefaultEmulatorForSystem(system.id!);
    if (userDefault != null) return userDefault;

    final configured = await EmulatorRepository.getDefaultEmulatorForSystem(
      system.id!,
    );

    List<CoreEmulatorModel> all;
    try {
      all = await loadEmulatorsForSystem(system);
    } catch (_) {
      // Enumeration failed → preserve prior behavior.
      return configured;
    }

    bool isInstalledUid(String? uid) {
      if (uid == null) return false;
      for (final e in all) {
        if (e.uniqueId == uid && e.isInstalled) return true;
      }
      return false;
    }

    // 2. Prefer a genuinely-installed standalone. This is what fixes the
    //    non-rooted case: even when a RetroArch core is (falsely) reported
    //    installed, a real standalone is the reliable choice.
    for (final e in all) {
      if (e.isInstalled && e.isStandalone) return e;
    }

    // 3. Fall back through installed configured default → any installed → raw.
    if (isInstalledUid(configured?.uniqueId)) return configured;
    for (final e in all) {
      if (e.isInstalled) return e;
    }
    return configured;
  }

  /// Logs the raw default-emulator state for [system] under the `[EmuSel]` tag.
  ///
  /// The bugs in this area were all *state* bugs — two emulators flagged as the
  /// system default, or an app default contradicting the user's pick — and they
  /// are invisible in a launch trace that only reports the winner. This prints
  /// the underlying rows so a log alone is enough to diagnose a report.
  static Future<void> _logSystemEmulatorState(SystemModel system) async {
    try {
      // Deliberately `loadEmulatorsForSystem`, the same probe the resolver uses,
      // NOT getEmulatorsForSystemCurrentOs: the latter cannot answer the install
      // question from a database row at all and leaves `isInstalled` false,
      // which would make this dump actively misleading.
      final all = await loadEmulatorsForSystem(system);
      final userDefault =
          await EmulatorRepository.getUserDefaultEmulatorForSystem(system.id!);
      final appDefaults = all.where((e) => e.isDefault).toList();

      _log.i(
        '[EmuSel]   available=${all.length} '
        'userDefault=${userDefault?.uniqueId ?? "<none>"} '
        'appDefaults=${appDefaults.map((e) => e.uniqueId).join(",")}',
      );
      if (appDefaults.length > 1) {
        _log.w(
          '[EmuSel]   anomaly - ${appDefaults.length} app defaults flagged for '
          '${system.folderName}',
        );
      }
      for (final e in all) {
        _log.i(
          '[EmuSel]     - ${e.uniqueId} name="${e.name}" '
          'standalone=${e.isStandalone} installed=${e.isInstalled} '
          'isDefault=${e.isDefault} core=${e.coreFilename ?? "-"} '
          'pkg=${e.androidPackageName ?? "-"}',
        );
      }
    } catch (e) {
      _log.w('[EmuSel] Could not dump emulator state: $e');
    }
  }

  /// Whether [uniqueId] is the emulator that supplies [coreName] for [system].
  ///
  /// Used to tell "we fell back to a core, but it happens to be the very core
  /// the user picked" (fine) from "we fell back to somebody else's core" (a
  /// silent substitution of the user's choice).
  static Future<bool> _emulatorProvidesCore(
    SystemModel system,
    String uniqueId,
    String coreName,
  ) async {
    if (system.id == null) return false;
    try {
      final all = await EmulatorRepository.getEmulatorsForSystemCurrentOs(
        system.id!,
      );
      for (final e in all) {
        if (e.uniqueId != uniqueId) continue;
        final file = e.coreFilename;
        if (file == null || file.isEmpty) return false;
        return file == coreName || _stripLibraryExtension(file) == coreName;
      }
    } catch (e) {
      // Enumeration failed — don't block a launch on a diagnostic check.
      _log.w('Could not verify emulator/core correspondence: $e');
      return true;
    }
    return false;
  }

  /// Strips a platform dynamic-library extension from a core filename.
  static String _stripLibraryExtension(String coreFilename) {
    if (coreFilename.endsWith('.dll')) {
      return coreFilename.substring(0, coreFilename.length - 4);
    }
    if (coreFilename.endsWith('.so')) {
      return coreFilename.substring(0, coreFilename.length - 3);
    }
    return coreFilename;
  }

  /// Resolves the identifier for the core assigned to the given system.
  ///
  /// When [preferredUniqueId] names an emulator that is itself a core, that core
  /// wins: the caller already resolved the user's choice and re-deriving the
  /// system default here would discard it.
  static Future<String?> _getCoreForSystem(
    SystemModel system, {
    String? preferredUniqueId,
  }) async {
    if (preferredUniqueId != null && system.id != null) {
      try {
        final all = await EmulatorRepository.getEmulatorsForSystemCurrentOs(
          system.id!,
        );
        for (final e in all) {
          if (e.uniqueId != preferredUniqueId) continue;
          final file = e.coreFilename;
          if (file == null || file.isEmpty) break;
          return Platform.isAndroid ? file : _stripLibraryExtension(file);
        }
      } catch (e) {
        _log.w('Could not resolve preferred core "$preferredUniqueId": $e');
      }
    }

    final emulator = await EmulatorRepository.getDefaultEmulatorForSystem(
      system.id!,
    );

    if (emulator != null) {
      // `?.` matters: a SQL NULL arrives as Dart null, and `null.toString()`
      // launders it into the string "null", which passes every null check
      // downstream and reaches RetroArch as LIBRETRO="null" — a blank screen
      // with nothing in the log to explain it. Emulators that supply no core of
      // their own (a standalone, a malformed config entry) can hold the system
      // default, so this is a reachable state, not a defensive one.
      final coreFilename = emulator['core_filename']?.toString();

      if (coreFilename == null || coreFilename.isEmpty) {
        _log.e(
          'Default emulator "${emulator['unique_identifier']}" for system '
          '${system.folderName} has no core filename',
        );
        return null;
      }

      return Platform.isAndroid
          ? coreFilename
          : _stripLibraryExtension(coreFilename);
    }

    _log.e('No default emulator found for system ${system.folderName}');
    return null;
  }

  /// Retrieves the user-assigned standalone emulator for a system if applicable.
  ///
  /// [preferredUniqueId] is the emulator the caller already resolved for this
  /// launch (a per-game override or the system default). If it names one of this
  /// system's standalones, it wins outright — re-deriving the default here is
  /// what used to drop the user's choice on the floor when the JSON launch path
  /// declined to handle it.
  static Future<Map<String, dynamic>?> _getStandaloneEmulatorForSystem(
    SystemModel system, {
    String? preferredUniqueId,
  }) async {
    if (system.id == null) return null;

    try {
      final standalones =
          await EmulatorRepository.getStandaloneEmulatorsBySystemId(system.id!);

      if (standalones.isEmpty) {
        return null;
      }

      Map<String, dynamic>? userDefault;
      if (preferredUniqueId != null) {
        for (final standalone in standalones) {
          if (standalone['unique_identifier']?.toString() ==
              preferredUniqueId) {
            userDefault = standalone;
            break;
          }
        }
      }

      if (userDefault == null) {
        for (final standalone in standalones) {
          if (standalone['is_user_default'] == 1) {
            userDefault = standalone;
            break;
          }
        }
      }

      if (userDefault == null) {
        return null;
      }

      if (!Platform.isAndroid) {
        final path = userDefault['emulator_path']?.toString();
        if (path == null || path.isEmpty) {
          return null;
        }

        final file = File(path);
        if (!await file.exists()) {
          return null;
        }
      }

      return userDefault;
    } catch (e) {
      _log.e('Error getting standalone emulator: $e');
      return null;
    }
  }

  /// Internal logic for launching standalone emulators on Android.
  static Future<GameLaunchResult> _launchStandaloneAndroid(
    BuildContext context,
    SystemModel system,
    GameModel game,
    Map<String, dynamic> emulator,
  ) async {
    try {
      final packageName = emulator['android_package_name']?.toString();
      final activityName = emulator['android_activity_name']?.toString();

      if (packageName == null || packageName.isEmpty) {
        _log.e('Missing Android package for standalone emulator');
        return GameLaunchResult.failure(
          AppLocale.emulatorNotConfigured.getString(context),
          'Missing Android package name for ${emulator['name']}',
        );
      }

      if (activityName == null || activityName.isEmpty) {
        _log.w(
          'Standalone emulator ${emulator['name']} has no activity; falling back to package launcher',
        );
      }

      const platform = MethodChannel('com.neogamelab.neostation/game');
      GamepadNavigationManager.reactivate();
      await platform.invokeMethod('setGamepadBlock', {'block': true});

      final romPath = game.romPath!;
      final dataUri =
          romPath.startsWith('content://') || romPath.startsWith('file://')
          ? romPath
          : Uri.file(romPath).toString();

      final result = await platform.invokeMethod('launchGenericIntent', {
        'package': packageName,
        'activity': activityName,
        'action': 'android.intent.action.VIEW',
        'data': dataUri,
        'activity_flags': <String>[],
        'keep_saf_uri': false,
      });

      if (result == true) {
        await FavoritesService.recordGamePlayed(game);
        GameSessionManager.registerGameLaunch(system, game);
        return GameLaunchResult.success();
      } else {
        _log.e('Failed to launch standalone emulator on Android');
        GamepadNavigationManager.reactivate();
        await platform.invokeMethod('setGamepadBlock', {'block': false});
        if (!context.mounted) return GameLaunchResult.failure('', '');
        return GameLaunchResult.failure(
          AppLocale.failedToLaunchStandalone
              .getString(context)
              .replaceFirst('{name}', emulator['name']),
          'The emulator may not be installed or the app is not responding',
        );
      }
    } catch (e) {
      _log.e('Error launching standalone emulator on Android: $e');
      GamepadNavigationManager.reactivate();
      const platform = MethodChannel('com.neogamelab.neostation/game');
      await platform.invokeMethod('setGamepadBlock', {'block': false});
      if (!context.mounted) return GameLaunchResult.failure('', '');

      if (e is PlatformException) {
        return GameLaunchResult.failure(
          e.message ?? 'Platform error',
          'Code: ${e.code}\nDetails: ${e.details}',
        );
      }
      return GameLaunchResult.failure(
        AppLocale.launchFailed.getString(context),
        e.toString(),
      );
    }
  }

  /// Internal logic for launching standalone emulators on Desktop.
  static Future<GameLaunchResult> _launchStandaloneDesktop(
    BuildContext context,
    SystemModel system,
    GameModel game,
    Map<String, dynamic> emulator,
  ) async {
    try {
      final emulatorPath = emulator['emulator_path']?.toString();
      final launchArgs =
          emulator['launch_arguments']?.toString() ?? '"{rom_path}"';

      if (emulatorPath == null || emulatorPath.isEmpty) {
        _log.e('Emulator path not configured');
        return GameLaunchResult.failure(
          AppLocale.emulatorNotConfigured.getString(context),
          'Path not set for ${emulator['name']}',
        );
      }

      final emulatorFile = File(emulatorPath);
      if (!await emulatorFile.exists()) {
        if (!context.mounted) return GameLaunchResult.failure('', '');
        _log.e('Emulator not found: $emulatorPath');
        return GameLaunchResult.failure(
          AppLocale.executableNotFound.getString(context),
          'Path: $emulatorPath',
        );
      }

      final romPath = game.romPath!;
      final args = launchArgs
          .replaceAll('{rom_path}', romPath)
          .replaceAll('{emulator_path}', emulatorPath);

      final argList = _parseCommandArguments(args);
      final process = await LinuxHostProcess.start(emulatorPath, argList);

      final diagnostics = EmulatorLaunchDiagnostics.attach(
        process,
        emulatorPath,
        argList,
      );

      GamepadNavigationManager.deactivateAll();

      process.exitCode
          .then((exitCode) async {
            _log.i('Standalone emulator exited with code: $exitCode');
            diagnostics.reportExit(exitCode);
            await Future.delayed(Duration(seconds: 2));
            bool stillRunning = false;
            if (GameSessionManager.launchedEmulatorExe != null) {
              stillRunning = await _isProcessRunning(
                GameSessionManager.launchedEmulatorExe!,
              );
            }

            if (!stillRunning &&
                (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
              GameSessionManager.endGameSession();
            }
          })
          .catchError((error) {
            _log.e('Error monitoring standalone emulator: $error');
            if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
              GameSessionManager.endGameSession();
            }
          });

      final exeName = path.basename(emulatorPath);
      GameSessionManager.registerGameLaunch(system, game, exeName);
      await FavoritesService.recordGamePlayed(game);

      return GameLaunchResult.success();
    } catch (e) {
      _log.e('Error launching standalone emulator: $e');
      GamepadNavigationManager.reactivate();
      if (!context.mounted) return GameLaunchResult.failure('', '');
      return GameLaunchResult.failure(
        AppLocale.failedToLaunchStandalone
            .getString(context)
            .replaceFirst('{name}', emulator['name']),
        e.toString(),
      );
    }
  }

  /// Parses a command-line argument string into an Android Intent extras map.
  /// Resolves the concrete RetroArch package variant for a JSON launch.
  ///
  /// The system JSON hardcodes the base `com.retroarch` package, but the user
  /// may have a different variant installed (e.g. `com.retroarch.aarch64`),
  /// stored on their default emulator record. All RetroArch variants share the
  /// same launch activity, so only the package and the `CONFIGFILE` extra's
  /// path need patching — substituting a *standalone* emulator's package here
  /// would instead produce an unresolvable intent (standalone package +
  /// RetroArch activity → ActivityNotFound), so the substitution is gated on
  /// the default emulator itself being a RetroArch variant.
  ///
  /// Returns the package to launch and mutates [extras] in place. For non-
  /// RetroArch intents it returns [package] unchanged and leaves [extras] alone.
  static Future<String> _resolveRetroArchVariant(
    String package,
    List<Map<String, dynamic>> extras,
    SystemModel system,
  ) async {
    if (!package.startsWith(CoreEmulatorModel.retroArchPackagePrefix)) {
      return package;
    }

    var resolved = package;
    try {
      final defaultEmu = await EmulatorRepository.getDefaultEmulatorForSystem(
        system.id!,
      );
      if (defaultEmu != null && defaultEmu.isRetroArch) {
        final candidate = defaultEmu.androidPackageName!;
        // Substitute only a variant that is actually installed. `is_default`
        // records which variant was *configured*, not which one exists, and
        // trusting it blindly is how a launch gets addressed to a RetroArch
        // build the user never had.
        if (await EmulatorRepository.isRetroArchVariantInstalled(candidate)) {
          resolved = candidate;
        } else {
          _log.w(
            'Android: Configured RetroArch variant "$candidate" is not '
            'installed; keeping "$package"',
          );
        }
      }
    } catch (e) {
      _log.e('Error resolving RetroArch package variant: $e');
    }

    // Point the RetroArch CONFIGFILE extra at the resolved variant's config
    // directory (only the non-base variants live under their own package dir).
    if (resolved != CoreEmulatorModel.retroArchPackagePrefix) {
      for (final extra in extras) {
        if (extra['key'] == 'CONFIGFILE') {
          final currentPath = extra['value'].toString();
          if (currentPath.contains('/com.retroarch/')) {
            extra['value'] = currentPath.replaceAll(
              '/com.retroarch/',
              '/$resolved/',
            );
          }
        }
      }
    }

    return resolved;
  }

  static Map<String, dynamic> _parseArgsToExtras(String argsStr) {
    if (argsStr.isEmpty) return {};

    final extras = <String, dynamic>{};
    final args = _parseCommandArguments(argsStr);

    for (int i = 0; i < args.length; i++) {
      final arg = args[i];
      if (arg == '-e' || arg == '--es') {
        if (i + 2 < args.length) {
          extras[args[i + 1]] = args[i + 2];
          i += 2;
        }
      } else if (arg == '--ez') {
        if (i + 2 < args.length) {
          extras[args[i + 1]] = args[i + 2] == 'true' || args[i + 2] == '1';
          i += 2;
        }
      } else if (arg == '--ei') {
        if (i + 2 < args.length) {
          extras[args[i + 1]] = int.tryParse(args[i + 2]) ?? 0;
          i += 2;
        }
      } else if (arg == '--esa') {
        if (i + 2 < args.length) {
          extras[args[i + 1]] = args[i + 2]
              .split(',')
              .map((e) => e.trim())
              .toList();
          i += 2;
        }
      }
    }
    return extras;
  }

  /// Tokenizes a command string into discrete arguments, respecting double quotes.
  static List<String> _parseCommandArguments(String args) {
    final List<String> result = [];
    final buffer = StringBuffer();
    bool inQuotes = false;

    for (int i = 0; i < args.length; i++) {
      final char = args[i];

      if (char == '"') {
        inQuotes = !inQuotes;
      } else if (char == ' ' && !inQuotes) {
        if (buffer.isNotEmpty) {
          result.add(buffer.toString());
          buffer.clear();
        }
      } else {
        buffer.write(char);
      }
    }

    if (buffer.isNotEmpty) {
      result.add(buffer.toString());
    }

    return result;
  }

  /// Rewrites a relative `-L <core>` argument to an absolute path in [coresDir].
  ///
  /// Leaves the value alone when it is already absolute, and when the file is
  /// not actually in [coresDir] — a wrong absolute path turns RetroArch's own
  /// "core not found" message into a silent black screen, so an unresolvable
  /// name is better left for RetroArch to report.
  @visibleForTesting
  static Future<List<String>> absolutizeRetroArchCore(
    List<String> args,
    String coresDir,
  ) => _absolutizeRetroArchCore(args, coresDir);

  static Future<List<String>> _absolutizeRetroArchCore(
    List<String> args,
    String coresDir,
  ) async {
    final out = List<String>.from(args);
    for (var i = 0; i < out.length - 1; i++) {
      if (out[i] != '-L') continue;

      final core = out[i + 1];
      if (core.isEmpty || path.isAbsolute(core)) continue;

      // Some entries write `cores/foo_libretro.so`; only the filename is ours
      // to relocate.
      final resolved = path.join(coresDir, path.basename(core));
      if (await File(resolved).exists()) {
        out[i + 1] = resolved;
      } else {
        _log.w('RetroArch core "$core" not found in $coresDir');
      }
    }
    return out;
  }

  /// Resolves the absolute path for a specific RetroArch core library.
  static Future<String?> _getCoreFullPath(String coreName) async {
    try {
      final detectedEmulators =
          await EmulatorRepository.getUserDetectedEmulators();
      final retroArch = detectedEmulators['RetroArch'];
      if (retroArch == null) return null;

      final coresDir = await _getRetroArchCoresDirectory(retroArch);

      String fullCoreName;
      if (Platform.isWindows) {
        if (coreName.endsWith('.dll')) {
          fullCoreName = coreName;
        } else if (coreName.endsWith('_libretro')) {
          fullCoreName = '$coreName.dll';
        } else {
          fullCoreName = '${coreName}_libretro.dll';
        }
      } else if (Platform.isMacOS) {
        if (coreName.endsWith('.dylib')) {
          fullCoreName = coreName;
        } else if (coreName.endsWith('_libretro')) {
          fullCoreName = '$coreName.dylib';
        } else {
          fullCoreName = '${coreName}_libretro.dylib';
        }
      } else if (Platform.isAndroid) {
        if (coreName.endsWith('.so')) {
          fullCoreName = coreName;
        } else {
          if (coreName.contains('_android')) {
            fullCoreName = '$coreName.so';
          } else if (coreName.endsWith('_libretro')) {
            fullCoreName = '${coreName}_android.so';
          } else {
            fullCoreName = '${coreName}_libretro_android.so';
          }
        }
      } else {
        if (coreName.endsWith('.so')) {
          fullCoreName = coreName;
        } else if (coreName.endsWith('_libretro')) {
          fullCoreName = '$coreName.so';
        } else {
          fullCoreName = '${coreName}_libretro.so';
        }
      }

      final corePath = path.join(coresDir, fullCoreName);

      if (await File(corePath).exists()) {
        return corePath;
      } else {
        return null;
      }
    } catch (e) {
      _log.e('Error getting core path: $e');
      return null;
    }
  }

  /// Resolves the optimal directory for RetroArch cores based on the platform and installation type.
  ///
  /// Supports Flatpak, AppImage, and standard installation discovery on Linux.
  static Future<String> _getRetroArchCoresDirectory(
    EmulatorModel retroArch,
  ) async {
    final retroArchDir = path.dirname(retroArch.path);

    if (Platform.isLinux) {
      // Cores are almost never beside the executable here, and the install type
      // is not readable from the path: an EmuDeck launcher script is a
      // `flatpak run` wrapper but looks like a plain shell script, so the old
      // `path.contains('flatpak')` test missed it and sent the launch at a
      // cores directory that does not exist. Probe the known layouts instead.
      final resolved = await LinuxEmulatorDiscovery.resolveRetroArchCoresDir(
        retroArch.path,
      );
      if (resolved != null) return resolved;

      // Nothing exists yet; hand back the most likely location so the caller's
      // "cores directory not found" message names somewhere actionable.
      return LinuxEmulatorDiscovery.retroArchCoresDirCandidates(
        retroArch.path,
      ).first;
    } else if (Platform.isMacOS) {
      final homeDir = ConfigService.getRealHomePath();
      return path.join(homeDir, 'Library/Application Support/RetroArch/cores');
    } else {
      return path.join(retroArchDir, 'cores');
    }
  }

  /// Checks if the default emulator (RetroArch) is currently running on the host system.
  static Future<bool> _isDefaultEmulatorRunning() async {
    if (Platform.isWindows) return await _isProcessRunning('retroarch.exe');
    if (Platform.isLinux || Platform.isMacOS) {
      return await _isProcessRunningUnix('retroarch');
    }
    return false;
  }

  /// Checks for a running process on Windows using the tasklist command.
  static Future<bool> _isProcessRunning(String processName) async {
    if (!Platform.isWindows) return false;

    try {
      final result = await Process.run('tasklist', [
        '/FI',
        'IMAGENAME eq $processName',
        '/NH',
      ]);
      return result.stdout.toString().toLowerCase().contains(
        processName.toLowerCase(),
      );
    } catch (e) {
      _log.e('Error checking if $processName is running: $e');
      return false;
    }
  }

  /// Checks for a running process on Unix-like systems using the pgrep command.
  static Future<bool> _isProcessRunningUnix(String processName) async {
    if (!Platform.isLinux && !Platform.isMacOS) return false;

    try {
      // On the host, because a sandbox has its own PID namespace and would see
      // none of the emulators it started.
      final result = await LinuxHostProcess.run('pgrep', [
        '-i',
        '-f',
        processName,
      ]);
      return result.exitCode == 0;
    } catch (e) {
      _log.e('Error checking if $processName is running (unix): $e');
      return false;
    }
  }

  /// Handles application re-entry (foregrounding) to detect session termination.
  static Future<void> handleAppResumed() async {
    if (GameSessionManager.isGameLaunched) {
      if (Platform.isLinux) return;
      // Embedded runtimes own their native lifetime, not iOS foreground edges.
      if (Platform.isIOS && EmbeddedIOSSessionStatus.isEmbedded(
          GameSessionManager.launchedEmulatorExe)) {
        return;
      }

      final isDesktop =
          Platform.isWindows || Platform.isLinux || Platform.isMacOS;
      final gracePeriod = isDesktop ? 10 : 2;
      final timeSinceLaunch = DateTime.now().difference(
        GameSessionManager.gameLaunchTime!,
      );

      if (timeSinceLaunch.inSeconds > gracePeriod) {
        bool emulatorStillRunning = false;

        if (GameSessionManager.launchedEmulatorExe != null) {
          emulatorStillRunning = await _isProcessRunning(
            GameSessionManager.launchedEmulatorExe!,
          );
        } else {
          emulatorStillRunning = await _isDefaultEmulatorRunning();
        }

        if (!emulatorStillRunning) {
          _log.i(
            'GameService: Emulator process not detected after grace period. Ending session.',
          );
          await GameSessionManager.endGameSession();
        }
      }
    } else {
      GamepadNavigationManager.reactivate();
    }
  }

  /// High-level emulator status check.
  static Future<bool> isEmulatorRunning([String? processName]) async {
    if (processName != null) return await isProcessRunning(processName);
    return await _isDefaultEmulatorRunning();
  }

  /// Verifies if a process is running on desktop platforms.
  static Future<bool> isProcessRunning(String processName) async {
    if (Platform.isIOS && EmbeddedIOSSessionStatus.handles(processName)) {
      return EmbeddedIOSSessionStatus.isActive(processName);
    }
    if (Platform.isWindows) return await _isProcessRunning(processName);
    if (Platform.isLinux || Platform.isMacOS) {
      final unixName = processName.replaceAll(
        RegExp(r'\.exe$', caseSensitive: false),
        '',
      );
      return await _isProcessRunningUnix(unixName);
    }
    return false;
  }
}
