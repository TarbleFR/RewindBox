import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:external_folder_access/external_folder_access.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';

import '../l10n/dolphin_import_locale.dart';
import '../l10n/wiimmfi_locale.dart';

import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../models/dolphin_phone_shake_settings.dart';
import 'retro_achievements_session_service.dart';
import 'logger_service.dart';
import 'diagnostics_directory.dart';
import 'dolphin_system_files.dart';
import 'wiimmfi/wiimmfi_service.dart';
import 'local_dev_vpn_route_service.dart';
import 'pairing_file_service.dart';
import 'storage/storage_import_activity.dart';
import 'storage/storage_picker_copies.dart';

/// IPL slots exposed by the native GameCube playlist.
enum DolphinIplRegion { usa, eur, jap }

class DolphinImportResult {
  final int imported;
  final int rejected;
  final List<String> errors;

  const DolphinImportResult({
    required this.imported,
    required this.rejected,
    this.errors = const [],
  });
}

class DolphinLaunchReport {
  final bool ready;
  final String message;
  final String? failedStage;
  final String? errorCode;
  final String logPath;
  final Map<String, bool> gates;

  const DolphinLaunchReport({
    required this.ready,
    required this.message,
    required this.logPath,
    required this.gates,
    this.failedStage,
    this.errorCode,
  });
}

/// Owns the private Dolphin library and the strict native launch transaction.
///
/// The service is intentionally not a general emulator router. Every public
/// entry point rejects any system other than `gc` or `wii` before touching JIT,
/// storage, Metal or the native core.
class DolphinInternalV2Service {
  DolphinInternalV2Service._();

  static const MethodChannel _channel = MethodChannel(
    'neostation/dolphin_internal',
  );
  static final _log = LoggerService.instance;
  static bool _systemImportBusy = false;
  static bool _launchInProgress = false;
  static Future<void>? _layoutFuture;

  /// Session logs, `dolphin-<ISO>.jsonl` (one per launch); never the
  /// persistent log `dolphin-persistent.jsonl`.
  static final RegExp _sessionLogName = RegExp(
    r'^dolphin-(?!persistent\.jsonl$).*\.jsonl$',
  );

  static const Set<String> _gameCubeExtensions = {
    'iso',
    'gcm',
    'ciso',
    'gcz',
    'rvz',
    'wia',
    'tgc',
  };
  static const Set<String> _wiiExtensions = {
    'iso',
    'ciso',
    'gcz',
    'rvz',
    'wia',
    'wbfs',
    'wad',
  };

  static const int _iplSize = 2 * 1024 * 1024;
  static const Set<int> _ntscIplCrc32 = {
    0x6DAC1F2A,
    0xD5E6FEEA,
    0xD235E3F9,
    0x86573808,
    0x667D0B64,
  };
  static const Set<int> _palIplCrc32 = {0x4F319F43, 0xAD1B7F16};

  static bool isDolphinSystem(String folderName) {
    final normalized = folderName.trim().toLowerCase();
    return normalized == 'gc' || normalized == 'wii';
  }

  /// Phone-shake preferences of the first emulated Wii Remote (Build 442):
  /// `enabled` and `sensitivity` (`low`, `medium`, `high`). They live in the
  /// native user defaults read by the overlay; a running session re-reads
  /// them at once. Returns null when the bridge is unavailable.
  static Future<DolphinPhoneShakeSettings?> phoneShakeSettings() async {
    if (!Platform.isIOS) return null;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'phoneShakeSettings',
      );
      return raw == null ? null : DolphinPhoneShakeSettings.fromMap(raw);
    } on PlatformException catch (error) {
      _log.w('Dolphin phone shake settings unavailable: ${error.message}');
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Writes the given preferences (a null field keeps its value). Returns the
  /// stored values, or null when the native side rejected or lacks them.
  static Future<DolphinPhoneShakeSettings?> setPhoneShakeSettings({
    bool? enabled,
    String? sensitivity,
  }) async {
    if (!Platform.isIOS) return null;
    if (sensitivity != null &&
        !DolphinPhoneShakeSettings.sensitivities.contains(sensitivity)) {
      return null;
    }
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'setPhoneShakeSettings',
        <String, dynamic>{'enabled': ?enabled, 'sensitivity': ?sensitivity},
      );
      return raw == null ? null : DolphinPhoneShakeSettings.fromMap(raw);
    } on PlatformException catch (error) {
      _log.w('Dolphin phone shake settings rejected: ${error.message}');
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static Set<String> extensionsFor(String folderName) {
    switch (_normalizeSystem(folderName)) {
      case 'gc':
        return _gameCubeExtensions;
      case 'wii':
        return _wiiExtensions;
      default:
        return const {};
    }
  }

  static Future<Directory> rootDirectory() async {
    final support = await getApplicationSupportDirectory();
    return Directory(path.join(support.path, 'NeoStation', 'Dolphin'));
  }

  /// Hidden root used only by the gc/wii-specific scanner branch.
  static Future<String> scanRootPath() async {
    final root = await rootDirectory();
    return path.join(root.path, 'Library');
  }

  static Future<Directory> libraryDirectory(String folderName) async {
    final system = _normalizeSystem(folderName);
    final root = await rootDirectory();
    return Directory(path.join(root.path, 'Library', system));
  }

  static Future<void> ensureLayout() async {
    // Share initialization across the scanner, the import menu and logging.
    // Recreating User/Wii during a snapshot rename could obstruct the commit.
    final future = _layoutFuture ??= _initializeLayout();
    try {
      await future;
    } catch (_) {
      if (identical(_layoutFuture, future)) _layoutFuture = null;
      rethrow;
    }
  }

  static Future<void> _initializeLayout() async {
    final root = await rootDirectory();
    for (final name in ['Wii', 'GC']) {
      await DolphinSystemFiles.recover(
        Directory(path.join(root.path, 'User', name)),
      );
    }
    final directories = <String>[
      'Library/gc',
      'Library/wii',
      'User/Config',
      'User/GC/USA',
      'User/GC/EUR',
      'User/GC/JAP',
      'User/Wii',
      'User/StateSaves',
      'User/Load/Textures',
      'User/Dump',
      'Saves',
      'ShaderCache',
      'Logs',
      'Metadata/IPL',
      'CrashMarkers',
    ];
    for (final relative in directories) {
      await Directory(path.join(root.path, relative)).create(recursive: true);
    }
    await sharedSystemDirectory('wii');
    await _recoverPreviousCrash(root);
  }

  static Future<DolphinImportResult> importGames(
    String folderName,
  ) => StorageImportActivity.run(() async {
    final system = _normalizeSystem(folderName);
    await ensureLayout();
    final extensions = extensionsFor(system).toList()..sort();
    final selection = await FilePicker.pickFiles(
      allowMultiple: true,
      type: FileType.custom,
      allowedExtensions: extensions,
      withData: false,
      lockParentWindow: true,
    );
    if (selection == null) {
      return const DolphinImportResult(imported: 0, rejected: 0);
    }

    final destination = await libraryDirectory(system);
    await destination.create(recursive: true);
    var imported = 0;
    var rejected = 0;
    final errors = <String>[];
    // Picked path -> length its import verified (docs/storage-audit-cleanup.md § 4).
    final verifiedCopies = <String, int>{};

    for (final picked in selection.files) {
      final sourcePath = picked.path;
      final extension = path
          .extension(picked.name)
          .replaceFirst('.', '')
          .toLowerCase();
      if (sourcePath == null || !extensions.contains(extension)) {
        rejected++;
        errors.add('${picked.name}: unsupported $system image extension.');
        continue;
      }
      final source = File(sourcePath);
      if (!await source.exists()) {
        rejected++;
        errors.add('${picked.name}: source file is not readable.');
        continue;
      }

      try {
        final output = await _uniqueDestination(destination, picked.name);
        await source.copy(output.path);
        final sourceLength = await source.length();
        final outputLength = await output.length();
        if (sourceLength <= 0 || sourceLength != outputLength) {
          await _deleteIfExists(output);
          throw FileSystemException('Copied image length mismatch');
        }
        imported++;
        verifiedCopies[sourcePath] = outputLength;
        await _appendLog(
          'import.game_complete',
          'Imported ${picked.name} into the private $system library.',
          {'system': system, 'bytes': outputLength},
        );
      } catch (error) {
        rejected++;
        errors.add('${picked.name}: $error');
        await _appendLog(
          'import.game_failed',
          'Could not import ${picked.name}.',
          {'system': system, 'error': '$error'},
        );
      }
    }
    // Once every pick is handled, the picker's copies of the verified
    // imports are not read again.
    for (final copy in verifiedCopies.entries) {
      await StoragePickerCopies.discardAfterVerifiedImport(
        copy.key,
        expectedLength: copy.value,
      );
    }
    return DolphinImportResult(
      imported: imported,
      rejected: rejected,
      errors: errors,
    );
  });

  static Future<bool> importIpl(DolphinIplRegion region) =>
      _withSystemImport(() async {
        await ensureLayout();
        final selection = await FilePicker.pickFiles(
          allowMultiple: false,
          type: FileType.custom,
          allowedExtensions: const ['bin'],
          withData: true,
          lockParentWindow: true,
        );
        if (selection == null || selection.files.isEmpty) return false;

        final picked = selection.files.single;
        Uint8List? bytes = picked.bytes;
        if (bytes == null && picked.path != null) {
          bytes = await File(picked.path!).readAsBytes();
        }
        if (bytes == null) {
          throw const FormatException('The selected IPL could not be read.');
        }
        await _installIpl(bytes, region);
        return true;
      });

  static Future<void> _installIpl(
    Uint8List bytes,
    DolphinIplRegion region,
  ) async {
    final validation = _validateIpl(bytes, region);
    if (!validation.accepted) {
      await _appendLog('ipl.rejected', validation.reason, {
        'slot': region.name.toUpperCase(),
        'size': bytes.length,
        'crc32': validation.crc32.toRadixString(16).padLeft(8, '0'),
      });
      throw FormatException(validation.reason);
    }

    final root = await rootDirectory();
    final slot = region.name.toUpperCase();
    await DolphinSystemFiles.replaceSnapshot(
      Directory(path.join(root.path, 'User', 'GC')),
      (stage) async {
        final target = File(path.join(stage.path, slot, 'IPL.bin'));
        await target.parent.create(recursive: true);
        await target.writeAsBytes(bytes, flush: true);
        return 1;
      },
      merge: true,
    );

    final manifest = File(
      path.join(root.path, 'Metadata', 'IPL', '$slot.json'),
    );
    await manifest.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'slot': slot,
        'size': bytes.length,
        'crc32': validation.crc32
            .toRadixString(16)
            .padLeft(8, '0')
            .toUpperCase(),
        'nintendoHeader': validation.nintendoHeader,
        'artXHeader': validation.artXHeader,
        'knownDump': true,
        'installedAt': DateTime.now().toUtc().toIso8601String(),
      }),
      flush: true,
    );
    await _appendLog('ipl.accepted', 'Validated and installed IPL $slot.', {
      'slot': slot,
      'crc32': validation.crc32,
    });
  }

  static Future<Set<DolphinIplRegion>> installedIplRegions() async {
    await ensureLayout();
    final root = await rootDirectory();
    final installed = <DolphinIplRegion>{};
    for (final region in DolphinIplRegion.values) {
      final slot = region.name.toUpperCase();
      final file = File(path.join(root.path, 'User', 'GC', slot, 'IPL.bin'));
      if (!await file.exists()) continue;
      try {
        final bytes = await file.readAsBytes();
        if (_validateIpl(bytes, region).accepted) installed.add(region);
      } catch (_) {
        // A stale/tampered file is never shown as installed.
      }
    }
    return installed;
  }

  static Future<T> _withSystemImport<T>(Future<T> Function() action) async {
    if (_systemImportBusy || _launchInProgress) {
      throw const DolphinSystemFilesException('busy');
    }
    _systemImportBusy = true;
    try {
      if (await _channel.invokeMethod<bool>('isRunning') != false) {
        throw const DolphinSystemFilesException('busy');
      }
      await ensureLayout();
      // The pick and the processing of the system files: an import for the
      // storage cleanup (review of phase 5d).
      return await StorageImportActivity.run(action);
    } finally {
      _systemImportBusy = false;
    }
  }

  /// Shared exclusion for Wii identity/settings mutations and game launches.
  static Future<T> withSystemMutation<T>(Future<T> Function() action) =>
      _withSystemImport(action);

  /// Visible in Files > On My iPhone > NeoStation > Dolphin. These are
  /// import folders, not the live NAND; copying here cannot alter a running game.
  static Future<Directory> sharedSystemDirectory(String folderName) async {
    final system = _normalizeSystem(folderName);
    final documents = await getApplicationDocumentsDirectory();
    final shared = Directory(path.join(documents.path, 'Dolphin'));
    for (final name in [
      'Wii',
      'GameCube/USA',
      'GameCube/EUR',
      'GameCube/JAP',
    ]) {
      await Directory(path.join(shared.path, name)).create(recursive: true);
    }
    return Directory(
      path.join(shared.path, system == 'wii' ? 'Wii' : 'GameCube'),
    );
  }

  static Future<int?> importSystemFolder(
    String folderName, {
    bool fromShared = false,
  }) => _withSystemImport(() async {
    final system = _normalizeSystem(folderName);
    const bookmark = 'dolphin-system-import';
    try {
      final selected = fromShared
          ? (await sharedSystemDirectory(system)).path
          : await ExternalFolderAccess.pickAndActivateFolder(key: bookmark);
      if (selected == null) return null;
      final root = await rootDirectory();
      if (system == 'wii') {
        return await DolphinSystemFiles.importWiiFolder(
          Directory(selected),
          Directory(path.join(root.path, 'User', 'Wii')),
        );
      }
      // Accept GC, GameCube, User/GC or their parent; never confuse a Wii
      // keys.bin with an IPL. Validate every selected slot before writing.
      final images = <DolphinIplRegion, Uint8List>{};
      for (final suffix in ['', 'GC', 'GameCube', 'User/GC']) {
        for (final region in DolphinIplRegion.values) {
          final file = File(
            path.join(selected, suffix, region.name.toUpperCase(), 'IPL.bin'),
          );
          if (!await file.exists()) continue;
          final real = await file.resolveSymbolicLinks();
          final sourceRoot = await Directory(selected).resolveSymbolicLinks();
          if (!path.isWithin(sourceRoot, real)) {
            throw const DolphinSystemFilesException('unsafePath');
          }
          final bytes = await file.readAsBytes();
          if (!_validateIpl(bytes, region).accepted) {
            throw const DolphinSystemFilesException('invalidIpl');
          }
          images[region] = bytes;
        }
        if (images.isNotEmpty) break;
      }
      if (images.isEmpty) {
        throw const DolphinSystemFilesException('invalidGameCube');
      }
      return await DolphinSystemFiles.replaceSnapshot(
        Directory(path.join(root.path, 'User', 'GC')),
        (stage) async {
          for (final entry in images.entries) {
            final file = File(
              path.join(stage.path, entry.key.name.toUpperCase(), 'IPL.bin'),
            );
            await file.parent.create(recursive: true);
            await file.writeAsBytes(entry.value, flush: true);
          }
          return images.length;
        },
        merge: true,
      );
    } finally {
      if (!fromShared) await ExternalFolderAccess.clearBookmark(key: bookmark);
    }
  });

  static Future<int?> importWiiSystemFiles() => _withSystemImport(() async {
    final selection = await FilePicker.pickFiles(
      allowMultiple: true,
      type: FileType.custom,
      allowedExtensions: const ['bin', 'pem'],
      withData: false,
    );
    if (selection == null) return null;
    if (selection.files.any(
      (file) =>
          file.path == null || !DolphinSystemFiles.wiiFiles.contains(file.name),
    )) {
      throw const DolphinSystemFilesException('invalidWiiFile');
    }
    final root = await rootDirectory();
    return DolphinSystemFiles.importWiiFiles(
      selection.files.map((file) => File(file.path!)).toList(),
      Directory(path.join(root.path, 'User', 'Wii')),
    );
  });

  static Future<DolphinLaunchReport> launch({
    required String folderName,
    required String gamePath,
    String? gameTitle,
    bool? wiimmfi,
  }) => _launchSession(
    folderName: folderName,
    gamePath: gamePath,
    gameTitle: gameTitle,
    wiimmfi: wiimmfi,
  );

  /// Boots the user's installed NAND title with the same JIT and session
  /// exclusion as a game.
  static Future<DolphinLaunchReport> launchWiiMenu() => _launchSession(
    folderName: 'wii',
    wiiSystemMenu: true,
    gameTitle: DolphinImportLocale.labelsFor(
      FlutterLocalization.instance.currentLocale,
    )['wiiMenuTitle'],
  );

  static Future<DolphinLaunchReport> _launchSession({
    required String folderName,
    String? gamePath,
    String? gameTitle,
    bool wiiSystemMenu = false,
    bool? wiimmfi,
  }) async {
    if (_systemImportBusy || _launchInProgress) {
      throw const DolphinSystemFilesException('busy');
    }
    _launchInProgress = true;
    try {
      if (await _channel.invokeMethod<bool>('isRunning') != false) {
        throw const DolphinSystemFilesException('busy');
      }
      await ensureLayout();
      final plan = !wiiSystemMenu && folderName.toLowerCase() == 'wii'
          ? await WiimmfiService.launchPlan(gamePath!, requested: wiimmfi)
          : (online: false, notice: null, patch: false);
      return await _launch(
        folderName: folderName,
        gamePath: gamePath,
        gameTitle: gameTitle,
        wiiSystemMenu: wiiSystemMenu,
        wiimmfi: plan.online,
        wiimmfiNotice: plan.notice,
        wiimmfiPatch: plan.online && plan.patch,
      );
    } catch (_) {
      rethrow;
    } finally {
      _launchInProgress = false;
    }
  }

  static Future<DolphinLaunchReport> _launch({
    required String folderName,
    String? gamePath,
    String? gameTitle,
    required bool wiiSystemMenu,
    bool wiimmfi = false,
    String? wiimmfiNotice,
    bool wiimmfiPatch = false,
  }) async {
    final system = _normalizeSystem(folderName);
    await ensureLayout();
    final root = await rootDirectory();
    final library = await libraryDirectory(system);
    final normalizedGame = wiiSystemMenu
        ? ''
        : path.normalize(path.absolute(gamePath!));
    final normalizedLibrary = path.normalize(path.absolute(library.path));
    if (wiiSystemMenu) {
      await DolphinSystemFiles.requireWiiMenuMetadata(
        Directory(path.join(root.path, 'User', 'Wii')),
      );
    } else if (!path.isWithin(normalizedLibrary, normalizedGame)) {
      final logPath = await _sessionLogPath(system: system);
      await _appendLogTo(
        logPath,
        'route.path_rejected',
        'The selected path is outside the private $system library.',
      );
      return DolphinLaunchReport(
        ready: false,
        message:
            'This game is not stored in RewindBox’s private Dolphin library.',
        failedStage: 'route.path_rejected',
        logPath: logPath,
        gates: _emptyGates(),
      );
    }
    final extension = path
        .extension(normalizedGame)
        .replaceFirst('.', '')
        .toLowerCase();
    if (!wiiSystemMenu && !extensionsFor(system).contains(extension)) {
      final logPath = await _sessionLogPath(system: system);
      await _appendLogTo(
        logPath,
        'image.extension_rejected',
        'Unsupported $system image extension: $extension.',
      );
      return DolphinLaunchReport(
        ready: false,
        message: 'This file format is not accepted for $system.',
        failedStage: 'image.extension_rejected',
        logPath: logPath,
        gates: _emptyGates(),
      );
    }

    final pairing = await _locatePairingFile();
    final logPath = await _sessionLogPath(system: system);
    final marker = File(
      path.join(root.path, 'CrashMarkers', 'active-session.json'),
    );
    if (pairing == null) {
      await _appendLogTo(
        logPath,
        'stikjit.pairing_missing',
        'No readable pairing file was found.',
      );
      return DolphinLaunchReport(
        ready: false,
        message:
            'Import a pairing file in RewindBox before launching Dolphin.',
        failedStage: 'stikjit.pairing_missing',
        logPath: logPath,
        gates: _emptyGates(),
      );
    }

    if (Platform.isIOS) {
      try {
        final route = await LocalDevVpnRouteService.ensureReachable();
        await _appendLogTo(
          logPath,
          'stikjit.localdevvpn_route_ready',
          'LocalDevVPN RemotePairing endpoint is reachable.',
          {
            'host': route.host,
            'port': route.port,
            'nativeElapsedMs': route.elapsedMs,
            'networkState': route.networkState,
          },
        );
      } on LocalDevVpnRouteException catch (error) {
        await _appendLogTo(
          logPath,
          'stikjit.localdevvpn_route_failed',
          error.message,
          {'code': error.code},
        );
        return DolphinLaunchReport(
          ready: false,
          message: error.message,
          failedStage: 'stikjit.localdevvpn_route_failed',
          errorCode: error.code,
          logPath: logPath,
          gates: _emptyGates(),
        );
      }
    }

    final systemDirectory = path.join(
      path.dirname(Platform.resolvedExecutable),
      'Sys',
    );
    await marker.writeAsString(
      jsonEncode({
        'state': 'preparing',
        'system': system,
        'bootKind': wiiSystemMenu ? 'wiiSystemMenu' : 'game',
        if (!wiiSystemMenu) 'gamePath': normalizedGame,
        'logPath': logPath,
        'startedAt': DateTime.now().toUtc().toIso8601String(),
      }),
      flush: true,
    );

    final raService = RetroAchievementsSessionService.shared;
    Map<String, Object?> raLaunch = const {};
    try {
      if (Platform.isIOS) {
        raLaunch = await raService.prepareLaunch(engine: 'dolphin', system: system,
          systemMenu: wiiSystemMenu,
          language: FlutterLocalization.instance.currentLocale?.toLanguageTag() ?? 'en');
      }
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'launchGame',
        {
          'system': system,
          'bootKind': wiiSystemMenu ? 'wiiSystemMenu' : 'game',
          'wiimmfi': wiimmfi,
          'wiimmfiNotice': ?wiimmfiNotice,
          // RewindBox's Wiimmfi patch, applied by the Core to a virtual disc.
          if (wiimmfi && wiimmfiPatch) 'wiimmfiPatch': true,
          'menuLabels': {
            ...DolphinImportLocale.labelsFor(FlutterLocalization.instance.currentLocale),
            // In-session Wiimmfi line: observed game steps online, or why the
            // Wii network is refused when an offline game asks for it.
            for (final key in [
              'wiimmfiMenuHelp',
              'wiimmfiSlow',
              'wiimmfiStageDns',
              'wiimmfiStageAuth',
              'wiimmfiStageProfile',
              'wiimmfiStageMatch',
              'wiimmfiStagePlayers',
              'wiimmfiStageSettings',
              'wiimmfiStageIdle',
              'wiimmfiStagePatch',
            ])
              key: WiimmfiLocale.labels(FlutterLocalization.instance.currentLocale)[key]!,
            if (system == 'wii' && !wiimmfi)
              'wiimmfiOfflineReason': WiimmfiLocale.labels(
                FlutterLocalization.instance.currentLocale,
              )[switch (wiimmfiNotice) {
                'undeclaredCopy' => 'wiimmfiOfflineCopy',
                'notDeclared' => 'wiimmfiOfflineNotDeclared',
                'servicesOff' => 'wiimmfiOfflineServicesOff',
                // The Wii Menu and an explicit offline launch.
                _ => 'wiimmfiOfflineChosen',
              }]!,
          },
          if (!wiiSystemMenu) 'gamePath': normalizedGame,
          'gameTitle': gameTitle?.trim().isNotEmpty == true
              ? gameTitle!.trim()
              : path.basenameWithoutExtension(normalizedGame),
          'userDirectory': path.join(root.path, 'User'),
          'systemDirectory': systemDirectory,
          'logPath': logPath,
          'pairingFilePath': pairing.path,
          'raSessionId': raLaunch['raSessionId'],
        },
      );
      final response = Map<String, dynamic>.from(raw ?? const {});
      final gates = <String, bool>{
        'stikjitConnected': response['stikjitConnected'] == true,
        'pidAttached': response['pidAttached'] == true,
        'legacyHandshakeValidated':
            response['legacyHandshakeValidated'] == true,
        'executableMemoryValidated':
            response['executableMemoryValidated'] == true,
        'jitArm64Initialized': response['jitArm64Initialized'] == true,
        'metalInitialized': response['metalInitialized'] == true,
        'imageAccepted': response['imageAccepted'] == true,
        'gameSubmitted': response['gameSubmitted'] == true,
      };
      final ready =
          response['success'] == true && gates.values.every((gate) => gate);
      final message =
          response['message']?.toString() ??
          (ready ? 'Dolphin started.' : 'Dolphin launch was refused.');
      final failedStage = response['failedStage']?.toString();

      if (ready) {
        await marker.writeAsString(
          jsonEncode({
            'state': 'running',
            'system': system,
            'bootKind': wiiSystemMenu ? 'wiiSystemMenu' : 'game',
            if (!wiiSystemMenu) 'gamePath': normalizedGame,
            'logPath': logPath,
            'authorizedAt': DateTime.now().toUtc().toIso8601String(),
          }),
          flush: true,
        );
      } else {
        await raService.finishLaunch(raLaunch);
        await _deleteIfExists(marker);
      }
      await _appendLogTo(
        logPath,
        ready ? 'launch.ready' : 'launch.refused',
        message,
        {'gates': gates, 'failedStage': ?failedStage},
      );
      return DolphinLaunchReport(
        ready: ready,
        message: message,
        failedStage: failedStage,
        logPath: logPath,
        gates: gates,
      );
    } on PlatformException catch (error) {
      await raService.finishLaunch(raLaunch);
      await _deleteIfExists(marker);
      await _appendLogTo(
        logPath,
        'bridge.platform_exception',
        error.message ?? error.code,
        {'code': error.code, 'details': '${error.details}'},
      );
      return DolphinLaunchReport(
        ready: false,
        message: error.message ?? 'The native Dolphin bridge failed.',
        failedStage: error.code,
        logPath: logPath,
        gates: _emptyGates(),
      );
    } catch (error, stackTrace) {
      await raService.finishLaunch(raLaunch);
      await _deleteIfExists(marker);
      await _appendLogTo(logPath, 'bridge.exception', '$error', {
        'stack': '$stackTrace',
      });
      return DolphinLaunchReport(
        ready: false,
        message: 'Dolphin launch failed: $error',
        failedStage: 'bridge.exception',
        logPath: logPath,
        gates: _emptyGates(),
      );
    }
  }

  static Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } finally {
      final root = await rootDirectory();
      final marker = File(
        path.join(root.path, 'CrashMarkers', 'active-session.json'),
      );
      await _deleteIfExists(marker);
      await _appendLog(
        'session.clean_stop',
        'Dolphin session stopped cleanly.',
      );
    }
  }

  static String _normalizeSystem(String folderName) {
    final normalized = folderName.trim().toLowerCase();
    if (normalized != 'gc' && normalized != 'wii') {
      throw ArgumentError.value(
        folderName,
        'folderName',
        'The internal Dolphin engine only accepts gc or wii.',
      );
    }
    return normalized;
  }

  static Future<void> _deleteIfExists(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Best-effort cleanup never replaces the original diagnostic.
    }
  }

  static Future<File> _uniqueDestination(
    Directory directory,
    String name,
  ) async {
    final safe = path.basename(name).replaceAll(RegExp(r'[\x00-\x1f]'), '_');
    var candidate = File(path.join(directory.path, safe));
    var suffix = 1;
    while (await candidate.exists()) {
      candidate = File(
        path.join(
          directory.path,
          '${path.basenameWithoutExtension(safe)} ($suffix)${path.extension(safe)}',
        ),
      );
      suffix++;
    }
    return candidate;
  }

  static _IplValidation _validateIpl(Uint8List bytes, DolphinIplRegion region) {
    final crc = _crc32(bytes);
    if (bytes.length != _iplSize) {
      return _IplValidation(
        false,
        'A retail GameCube IPL must be exactly 2 MiB.',
        crc,
      );
    }
    final header = latin1.decode(bytes.sublist(0, 0x100), allowInvalid: true);
    final hasNintendo = header.contains('Nintendo');
    final hasArtX = header.contains('ArtX Inc.');
    if (!hasNintendo || !hasArtX) {
      return _IplValidation(
        false,
        'The IPL header does not contain the expected Nintendo and ArtX identifiers.',
        crc,
        nintendoHeader: hasNintendo,
        artXHeader: hasArtX,
      );
    }
    final allBlank = bytes.every((byte) => byte == 0x00 || byte == 0xFF);
    if (allBlank) {
      return _IplValidation(false, 'The IPL content is blank.', crc);
    }
    final knownForSlot = region == DolphinIplRegion.eur
        ? _palIplCrc32.contains(crc)
        : _ntscIplCrc32.contains(crc);
    if (!knownForSlot) {
      return _IplValidation(
        false,
        'The IPL CRC32 is not a known retail dump for the selected region family.',
        crc,
        nintendoHeader: hasNintendo,
        artXHeader: hasArtX,
      );
    }
    return _IplValidation(
      true,
      'Valid retail IPL.',
      crc,
      nintendoHeader: hasNintendo,
      artXHeader: hasArtX,
    );
  }

  static int _crc32(Uint8List data) {
    var crc = 0xFFFFFFFF;
    for (final value in data) {
      crc ^= value;
      for (var bit = 0; bit < 8; bit++) {
        crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
      }
    }
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  static Future<File?> _locatePairingFile() async {
    if (await PairingFileService.hasStoredPairingFile()) {
      return PairingFileService.storedFile();
    }

    final roots = <Directory>[
      await getApplicationDocumentsDirectory(),
      await getApplicationSupportDirectory(),
    ];
    final preferredNames = <String>{
      'pairingfile.plist',
      'pairingfile.mobiledevicepairing',
      'pairrecord.plist',
    };
    File? fallback;
    for (final root in roots) {
      if (!await root.exists()) continue;
      try {
        await for (final entity in root.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is! File) continue;
          final relative = path.relative(entity.path, from: root.path);
          if (path.split(relative).length > 6) continue;
          final lower = path.basename(entity.path).toLowerCase();
          if (!lower.contains('pair') || await entity.length() < 128) continue;
          final validation = PairingFileService.inspectData(
            await entity.readAsBytes(),
          );
          if (validation != PairingFileValidation.validRemotePairing) continue;
          if (preferredNames.contains(lower)) return entity;
          fallback ??= entity;
        }
      } catch (_) {
        // Continue to the next app-owned root.
      }
    }
    return fallback;
  }

  static Map<String, bool> _emptyGates() => {
    'stikjitConnected': false,
    'pidAttached': false,
    'legacyHandshakeValidated': false,
    'executableMemoryValidated': false,
    'jitArm64Initialized': false,
    'metalInitialized': false,
    'imageAccepted': false,
    'gameSubmitted': false,
  };

  static Future<String> _sessionLogPath({required String system}) async {
    // One session log per launch, asked for only by _launch once the native
    // side reported no running session: keep the ten newest and bound the
    // persistent log like app.log (docs/storage-audit-cleanup.md § 4).
    final logs = await DiagnosticsDirectory.directory(system: system, service: 'Dolphin');
    await StorageLogRotation.keepNewest(logs, name: _sessionLogName, keep: 10);
    await StorageLogRotation.rotateAtSize(
      File(path.join((await DiagnosticsDirectory.directory(system: 'Dolphin')).path, 'dolphin-persistent.jsonl')),
    );
    final name = DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
    return path.join(logs.path, 'dolphin-$name.jsonl');
  }

  static Future<void> _appendLog(
    String stage,
    String message, [
    Map<String, dynamic>? details,
  ]) async {
    await ensureLayout();
    final logs = await DiagnosticsDirectory.directory(system: 'Dolphin');
    await _appendLogTo(
      path.join(logs.path, 'dolphin-persistent.jsonl'),
      stage,
      message,
      details,
    );
  }

  static Future<void> _appendLogTo(
    String logPath,
    String stage,
    String message, [
    Map<String, dynamic>? details,
  ]) async {
    final entry = <String, dynamic>{
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'engine': 'dolphin_internal',
      'stage': stage,
      'message': message,
      ...?details,
    };
    await File(logPath).parent.create(recursive: true);
    await File(logPath).writeAsString(
      '${jsonEncode(entry)}\n',
      mode: FileMode.append,
      flush: true,
    );
    _log.i('[DolphinInternal][$stage] $message');
  }

  static Future<void> _recoverPreviousCrash(Directory root) async {
    final marker = File(
      path.join(root.path, 'CrashMarkers', 'active-session.json'),
    );
    if (!await marker.exists()) return;
    try {
      final payload = jsonDecode(await marker.readAsString());
      final state = payload is Map ? payload['state']?.toString() : null;
      final logPath = payload is Map ? payload['logPath']?.toString() : null;
      final stage = state == 'running'
          ? 'crash.after_launch_detected'
          : 'crash.before_launch_detected';
      if (logPath != null && logPath.isNotEmpty) {
        await _appendLogTo(
          logPath,
          stage,
          'RewindBox recovered an unclosed Dolphin session marker.',
        );
      }
      await marker.rename(
        '${marker.path}.${DateTime.now().millisecondsSinceEpoch}.recovered',
      );
    } catch (_) {
      await _deleteIfExists(marker);
    }
  }
}

class _IplValidation {
  final bool accepted;
  final String reason;
  final int crc32;
  final bool nintendoHeader;
  final bool artXHeader;

  const _IplValidation(
    this.accepted,
    this.reason,
    this.crc32, {
    this.nintendoHeader = false,
    this.artXHeader = false,
  });
}
