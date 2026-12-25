import 'dart:convert';
import 'dart:io';

import 'package:external_folder_access/external_folder_access.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/widgets.dart';
import 'package:libretro_internal_bridge/libretro_internal_bridge.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/library_link_locale.dart';
import '../l10n/libretro_locale.dart';
import '../models/game_model.dart';
import '../models/system_model.dart';
import '../repositories/system_repository.dart';
import 'config_service.dart';
import 'libretro_3ds_containers.dart';
import 'libretro_3ds_language.dart';
import 'libretro_core_catalog.dart';
import 'libretro_netplay_service.dart';
import 'libretro_resolution.dart';
import 'local_dev_vpn_route_service.dart';
import 'neostation_rom_library.dart';
import 'pairing_file_service.dart';
import 'launch_prerequisites.dart';
import 'retro_achievements_session_service.dart';
import 'logger_service.dart';
import 'libretro_bios_catalog.dart';
import 'diagnostics_directory.dart';
import 'storage/storage_import_activity.dart';
import 'storage/storage_picker_copies.dart';

class LibretroLaunchOutcome {
  const LibretroLaunchOutcome({
    required this.success,
    this.errorCode,
    this.technicalDetails = '',
    this.missingFiles,
    this.jitPairingExpired = false,
  });

  final bool success;
  final String? errorCode;
  final String technicalDetails;
  final bool jitPairingExpired;

  /// The file names the sentence of [errorCode] shows when they are not the
  /// technical details (a conditional BIOS that is missing: the details
  /// keep what the core answered).
  final String? missingFiles;

  /// What fills the `{files}` placeholder of the error sentence.
  String get messageFiles => missingFiles ?? technicalDetails;
}

/// Why a picked game was not imported.
enum LibretroRejectReason {
  /// The file type is not one this console opens.
  wrongType,

  /// The file could not be read (not downloaded from iCloud, access lost).
  unreadable,

  /// No space left on the device, or the copy is shorter than the original.
  noSpace,

  /// Any other copy error.
  copyFailed,

  /// The picked file has no content (0 bytes).
  empty,
}

/// One picked file that was not imported, and why.
class LibretroRejectedFile {
  const LibretroRejectedFile(this.name, this.reason);

  final String name;
  final LibretroRejectReason reason;
}

/// A `.cue` / `.m3u` that was imported while some of the files it names
/// could not be copied next to it. An empty [files] means the sheet itself
/// could not be read.
class LibretroMissingTracks {
  const LibretroMissingTracks(this.name, this.files);

  final String name;
  final List<String> files;
}

/// What [LibretroInternalService.copyReferencedTracks] found for one sheet.
class LibretroTrackCopy {
  const LibretroTrackCopy({this.missing = const <String>[], this.uncopied = const <String>[]});

  /// Names that do not exist next to the sheet.
  final List<String> missing;

  /// Names that exist but whose copy failed.
  final List<String> uncopied;

  bool get isEmpty => missing.isEmpty && uncopied.isEmpty;
}

class LibretroImportResult {
  const LibretroImportResult({
    required this.imported,
    required this.rejected,
    this.alreadyPresent = 0,
    this.importedPaths = const <String>[],
    this.systemFolder = '',
    this.createdLibraryRoot,
    this.rejectedFiles = const <LibretroRejectedFile>[],
    this.missingTracks = const <LibretroMissingTracks>[],
    this.uncopiedTracks = const <LibretroMissingTracks>[],
    this.acceptedExtensions = const <String>[],
    this.noImportableType = false,
  });

  /// Name and reason of each rejected file ([rejected] counts them).
  final List<LibretroRejectedFile> rejectedFiles;

  /// Imported cue sheets and playlists whose tracks are not all there.
  final List<LibretroMissingTracks> missingTracks;

  /// Imported sheets with tracks that exist next to them but failed to copy.
  final List<LibretroMissingTracks> uncopiedTracks;

  /// File types the console accepts (without the dot), sorted.
  final List<String> acceptedExtensions;

  /// The console has no file type that can be imported: nothing was asked.
  final bool noImportableType;

  final int imported;
  final int rejected;

  /// Picked games already in the chosen library (same name and size): not
  /// copied again.
  final int alreadyPresent;
  final List<String> importedPaths;

  /// System folder the games were copied into (`roms/<systemFolder>`), the
  /// system to rescan afterwards.
  final String systemFolder;

  /// NeoStation's own `roms` folder when it received the games because no
  /// library folder was registered: the caller registers it.
  final String? createdLibraryRoot;
}

/// A library folder imported games can go to: one of the user's registered
/// ROM folders, with the console's folder inside it.
class LibretroImportLibrary {
  const LibretroImportLibrary({required this.root, required this.directory});

  /// The registered folder.
  final String root;

  /// Where the games are copied: the console's folder of [root] (an alias
  /// folder such as "Nintendo 3DS" when the library has one), or [root]
  /// itself when it is a console folder.
  final String directory;

  String get name => path.basename(root);
}

class LibretroRetroArchCopy {
  const LibretroRetroArchCopy({
    required this.saves,
    required this.states,
    required this.system,
    this.emulator3dsFolder = false,
    this.alreadyPresent = 0,
    this.skipped = 0,
    this.skippedNames = const <String>[],
    this.foundFolders = 0,
    this.folderName = '',
  });

  /// Files already in RewindBox, kept as they are.
  final int alreadyPresent;

  /// Files not copied (over the size limit, unreadable, copy error).
  final int skipped;

  /// The first of the skipped files.
  final List<String> skippedNames;

  /// How many of `saves`, `states` and `system` the chosen folder holds.
  final int foundFolders;

  /// Name of the chosen folder.
  final String folderName;

  final int saves;
  final int states;
  final int system;

  /// The chosen folder is, or holds, the user folder of a Nintendo 3DS
  /// emulator (Azahar, Citra, Lime3DS: a `nand` or `sysdata` folder). Its
  /// system data is read by the 3DS import, not by this copy.
  final bool emulator3dsFolder;
  int get total => saves + states + system;
}

/// Embedded libretro engine: launches games of the systems listed in
/// [LibretroCoreCatalog] inside NeoStation, imports games into
/// NeoStation's own Files-visible `roms` folder and copies RetroArch saves
/// on request. Nothing is ever moved out of, or written into, RetroArch's
/// folders.
abstract final class LibretroInternalService {
  static final _log = LoggerService.instance;
  static const String _corePreferencePrefix = 'libretro_core_v1.';
  static const String retroArchChoice = 'retroarch';
  static const String _retroArchImportKey = 'libretro-retroarch-import';
  static const int _maxSystemFileBytes = 512 * 1024 * 1024;

  /// `library_name` the 3DS core declares (core_info fixture, `[HOST]
  /// loaded Azahar`): the native session names its option file after it,
  /// `Config/Azahar.json`.
  static const String _azaharLibraryName = 'Azahar';

  static bool handlesSystem(String folderName) =>
      Platform.isIOS && LibretroCoreCatalog.handles(folderName);

  /// Canonical catalog key of a system (see
  /// [LibretroCoreCatalog.canonicalSystem]): a system copy named after an
  /// alias folder during a scan still resolves to its bound system.
  static String systemKey(SystemModel system) => LibretroCoreCatalog.canonicalSystem(
        id: system.id,
        folders: system.folders,
        folderName: system.folderName,
      );

  /// [handlesSystem] for a system model, through [systemKey].
  static bool handlesSystemModel(SystemModel system) => handlesSystem(systemKey(system));

  static Future<Directory> rootDirectory() async {
    final documents = await getApplicationDocumentsDirectory();
    return Directory(path.join(documents.path, 'Libretro'));
  }

  static Future<Directory> _child(String name) async =>
      Directory(path.join((await rootDirectory()).path, name));

  static Future<Directory> systemDirectory() => _child('System');
  static Future<Directory> savesDirectory() => _child('Saves');
  static Future<Directory> statesDirectory() => _child('States');
  static Future<Directory> configDirectory() => _child('Config');
  static Future<Directory> cheatsDirectory() => _child('Cheats');

  /// One directory per imported skin (`Skins/<id>`).
  static Future<Directory> skinsDirectory() => _child('Skins');

  /// Journal of the last sessions, written by the native session as it goes
  /// (`session.log`, `previous-session.log`, `unfinished-session.log`), for
  /// diagnosing a launch failure or a session the process did not survive.
  static Future<Directory> logsDirectory({String? console}) =>
      DiagnosticsDirectory.directory(system: console ?? 'System', service: 'Libretro');

  /// Per-console frontend settings, written only by the native
  /// LibretroFrontendStore (`Config/Frontend/<console>.json`).
  static Future<Directory> frontendDirectory() async =>
      Directory(path.join((await configDirectory()).path, 'Frontend'));

  static Future<Directory> cacheDirectory() async {
    final caches = await getApplicationCacheDirectory();
    return Directory(path.join(caches.path, 'Libretro'));
  }

  static Future<void> ensureLayout() async {
    for (final directory in <Directory>[
      await rootDirectory(),
      await systemDirectory(),
      await savesDirectory(),
      await statesDirectory(),
      await configDirectory(),
      await frontendDirectory(),
      await cheatsDirectory(),
      await skinsDirectory(),
      await logsDirectory(),
      await cacheDirectory(),
    ]) {
      await directory.create(recursive: true);
    }
  }

  static String _preferenceKey(String systemFolder, String romName) =>
      '$_corePreferencePrefix${systemFolder.toLowerCase()}/$romName';

  /// Core chosen for one game: a core id, [retroArchChoice], or null for
  /// the system default.
  static Future<String?> coreChoiceFor(String systemFolder, String romName) async {
    final preferences = await SharedPreferences.getInstance();
    return preferences.getString(_preferenceKey(systemFolder, romName));
  }

  static Future<void> setCoreChoice(String systemFolder, String romName, String? choice) async {
    final preferences = await SharedPreferences.getInstance();
    final key = _preferenceKey(systemFolder, romName);
    if (choice == null) {
      await preferences.remove(key);
    } else {
      await preferences.setString(key, choice);
    }
  }

  static Future<List<String>> _bundledCores() async {
    try {
      return await LibretroInternalBridge.availableCores();
    } catch (error) {
      _log.w('Embedded libretro cores unavailable: $error');
      return const <String>[];
    }
  }

  /// True when this game should run inside NeoStation: its system has an
  /// embedded core present in this build, the file is readable here, and
  /// the user did not switch the game to the RetroArch app.
  static Future<bool> shouldLaunchEmbedded(SystemModel system, GameModel game) async {
    final key = systemKey(system);
    if (!handlesSystem(key)) return false;
    final romPath = game.romPath;
    if (romPath == null || romPath.isEmpty || !await File(romPath).exists()) return false;
    final choice = await coreChoiceFor(key, game.romname);
    if (choice == retroArchChoice) return false;
    final coreId = _resolveCoreId(key, choice);
    return coreId != null && (await _bundledCores()).contains(coreId);
  }

  static String? _resolveCoreId(String systemFolder, String? choice) {
    final binding = LibretroCoreCatalog.bindingFor(systemFolder);
    if (binding == null) return null;
    final allowed = <String>[binding.coreId, ...binding.alternatives];
    return choice != null && allowed.contains(choice) ? choice : binding.coreId;
  }

  /// Code arena, in bytes, of [coreId] when this build packages it with
  /// RewindBox's JIT interface: its record in the core collection's identity
  /// (`Runner.app/Libretro-native-identity.json`, embedded by the delivery)
  /// carries `jitInterface: 1` and `jitArenaBytes`, which
  /// build-utils/libretro_source_cores.py writes for the cores RewindBox
  /// compiles itself. 0 for every other core (official binaries), which then
  /// never starts the JIT helper.
  static Future<int> bundledJitArenaBytes(String coreId) async {
    if (!Platform.isIOS) return 0;
    final arenas = await (_jitArenas ??= bundledCollectionIdentity.then(jitArenasFromIdentity));
    return arenas[coreId] ?? 0;
  }

  static Future<Map<String, int>>? _jitArenas;

  /// Shared by the JIT configuration and the version display. The identity
  /// is immutable for the lifetime of this installation.
  static final Future<Object?> bundledCollectionIdentity = _readCollectionIdentity();

  static Future<Object?> _readCollectionIdentity() async {
    if (!Platform.isIOS) return null;
    try {
      final file = File(path.join(path.dirname(Platform.resolvedExecutable), 'Libretro-native-identity.json'));
      return jsonDecode(await file.readAsString());
    } catch (error) {
      _log.i('libretro: core identity unreadable ($error)');
      return null;
    }
  }

  /// The code arenas a core collection identity declares, by core id: only
  /// records with `jitInterface: 1` and a positive `jitArenaBytes`.
  static Map<String, int> jitArenasFromIdentity(Object? identity) {
    final cores = identity is Map ? identity['cores'] : null;
    if (cores is! List) return const <String, int>{};
    return <String, int>{
      for (final core in cores)
        if (core is Map &&
            core['id'] is String &&
            core['jitInterface'] == 1 &&
            core['jitArenaBytes'] is int &&
            (core['jitArenaBytes'] as int) > 0)
          core['id'] as String: core['jitArenaBytes'] as int,
    };
  }

  /// The libretro JIT helper transaction for [core], when this build packages
  /// it with RewindBox's JIT interface ([arenaBytes] > 0, from
  /// [bundledJitArenaBytes]): manual LocalDevVPN route, stored pairing file,
  /// then the native transaction, whose facts are logged one by one. Never
  /// inferred from a route or a previous launch; any missing step keeps the
  /// core's interpreter and never blocks the game. A failure also names its
  /// step ([LibretroJitPreparation.detail]), which the launch hands to the
  /// session journal: the session itself never sees the steps that stopped
  /// before the native transaction.
  static Future<LibretroJitPreparation> _prepareJit(LibretroCore core, int arenaBytes) async {
    if (arenaBytes <= 0 || !Platform.isIOS) return const LibretroJitPreparation.notRun();
    try {
      await LocalDevVpnRouteService.ensureReachable();
    } on LocalDevVpnRouteException catch (error) {
      _log.i('libretro JIT: LocalDevVPN route unavailable ($error); ${core.id} keeps its interpreter');
      return LibretroJitPreparation.failed('RB_JIT_VPN ${error.code}: ${error.message}');
    } catch (error) {
      _log.i('libretro JIT: LocalDevVPN route unavailable ($error); ${core.id} keeps its interpreter');
      return LibretroJitPreparation.failed('RB_JIT_VPN: $error');
    }
    if (!await PairingFileService.hasStoredPairingFile()) {
      _log.i('libretro JIT: no stored pairing file; ${core.id} keeps its interpreter');
      return const LibretroJitPreparation.failed('RB_JIT_NO_PAIRING: no stored pairing file');
    }
    try {
      final pairing = await PairingFileService.storedFile();
      final facts = await LibretroInternalBridge.prepareJit(
        pairingFilePath: pairing.path,
        bytes: arenaBytes,
      );
      final success = facts['success'] == true;
      _log.i(
        'libretro JIT for ${core.id}: success=$success code=${facts['code'] ?? ''} '
        'mode=${facts['mode']} helper=${facts['helperConnected']} attached=${facts['pidAttached']} '
        'prepared=${facts['prepared']} probe=${facts['executableProbe']} nonce=${facts['nonceProbe']} '
        'detached=${facts['detached']} completed=${facts['helperCompleted']} '
        'released=${facts['debuggerReleased']} capacity=${facts['capacity']} '
        'ms=${facts['elapsedMs']} ${facts['arena'] ?? ''} ${facts['message'] ?? ''}',
      );
      if (success) return const LibretroJitPreparation.succeeded();
      final detail =
          '${facts['code'] ?? 'RB_JIT_HELPER'}: ${facts['message'] ?? ''} '
          '(helper=${facts['helperConnected']} attached=${facts['pidAttached']} prepared=${facts['prepared']} '
          'probe=${facts['executableProbe']} nonce=${facts['nonceProbe']} detached=${facts['detached']} '
          'completed=${facts['helperCompleted']} ms=${facts['elapsedMs']})';
      final expired =
          LaunchPrerequisites.classifyPostRouteFailure(detail) ==
              LaunchPrerequisite.pairingFileExpired;
      return LibretroJitPreparation.failed(detail, pairingExpired: expired);
    } catch (error) {
      _log.w('libretro JIT for ${core.id} failed ($error); interpreter kept');
      final expired =
          LaunchPrerequisites.classifyPostRouteFailure('$error') ==
              LaunchPrerequisite.pairingFileExpired;
      return LibretroJitPreparation.failed(
        'RB_JIT_EXCEPTION: $error',
        pairingExpired: expired,
      );
    }
  }

  static Future<LibretroLaunchOutcome> launch({
    required SystemModel system,
    required GameModel game,
    required Locale locale,
    LibretroNetplayLaunchConfig? netplay,
  }) async {
    final key = systemKey(system);
    final binding = LibretroCoreCatalog.bindingFor(key);
    final console = LibretroCoreCatalog.consoleFor(key);
    final romPath = game.romPath;
    if (binding == null || console == null || romPath == null) {
      return const LibretroLaunchOutcome(success: false, errorCode: 'LIBRETRO_INVALID_REQUEST');
    }
    final choice = await coreChoiceFor(key, game.romname);
    final overrideCore = netplay?.coreIdOverride;
    final coreId = (overrideCore != null &&
            LibretroCoreCatalog.cores.containsKey(overrideCore))
        ? overrideCore
        : _resolveCoreId(key, choice)!;
    final core = LibretroCoreCatalog.cores[coreId]!;
    await ensureLayout();
    final biosDirectory = await systemDirectory();
    if (core.biosAnyOf.isNotEmpty) {
      var found = false;
      for (final name in core.biosAnyOf) {
        if (await File(path.join(biosDirectory.path, name)).exists()) {
          found = true;
          break;
        }
      }
      if (!found) {
        return LibretroLaunchOutcome(
          success: false,
          errorCode: 'LIBRETRO_BIOS_MISSING',
          technicalDetails: core.biosAnyOf.join(', '),
        );
      }
    }
    final missing = <String>[
      for (final name in core.biosAllOf)
        if (!await File(path.join(biosDirectory.path, name)).exists()) name,
    ];
    if (missing.isNotEmpty) {
      return LibretroLaunchOutcome(
        success: false,
        errorCode: 'LIBRETRO_BIOS_MISSING_ALL',
        technicalDetails: missing.join(', '),
      );
    }
    // The 3DS core refuses every encrypted NCCH whatever keys are
    // installed: say so before the session starts, with the header read.
    if (coreId == 'azahar') {
      final encrypted = await Libretro3dsNcch.encryptedGameDetail(romPath);
      if (encrypted != null) {
        _log.w('Embedded libretro launch refused: encrypted 3DS game ($encrypted) $romPath');
        return LibretroLaunchOutcome(
          success: false,
          errorCode: 'LIBRETRO_3DS_ENCRYPTED',
          technicalDetails: encrypted,
        );
      }
    }
    // RewindBox's JIT interface: a core RewindBox builds with its JIT gets the
    // session's code arena from the libretro JIT helper before the launch.
    final jitArenaBytes = await bundledJitArenaBytes(coreId);
    final jitPreparation = await _prepareJit(core, jitArenaBytes);
    final jitPrepared = jitPreparation.success;
    final raService = RetroAchievementsSessionService.shared;
    var raLaunch = await raService.prepareLaunch(engine: 'libretro', system: key,
      core: coreId, language: locale.toLanguageTag(), contentPath: romPath);
    final request = <String, Object?>{
      'coreId': coreId,
      'contentPath': path.normalize(romPath),
      'gameTitle': game.name,
      'console': console.id,
      'consoleName': console.name,
      'gameKey': '$key/${game.romname}',
      'systemDirectory': biosDirectory.path,
      'saveDirectory': (await savesDirectory()).path,
      'stateDirectory': (await statesDirectory()).path,
      'optionsDirectory': (await configDirectory()).path,
      'cheatsDirectory': (await cheatsDirectory()).path,
      'cacheDirectory': (await cacheDirectory()).path,
      'skinsDirectory': (await skinsDirectory()).path,
      'frontendDirectory': (await frontendDirectory()).path,
      'logsDirectory': (await logsDirectory(console: console.id)).path,
      'consoleGeometry': LibretroCoreCatalog.consoleGeometry(),
      'uiLocale': locale.toLanguageTag(),
      'retroLanguage': LibretroLocale.retroLanguage(locale),
      'uiText': LibretroLocale.nativeUI(locale),
      'optionDefaults': await _optionDefaultsFor(core, locale),
      'noJitOverrides': core.noJitOverrides,
      'jitOverrides': jitPrepared ? core.jitOverrides : const <String, String>{},
      'jitExpected': jitArenaBytes > 0,
      'jitPreparation': jitPreparation.detail,
      'lockedOptions': core.lockedOptions,
      'coreSettings': LibretroLocale.coreSettings(locale, core),
      // Internal resolution (Build 455): how the session recognizes the
      // core's resolution option among those it declares.
      'resolution': LibretroResolution.nativeRules(),
      'raSessionId': raLaunch['raSessionId'],
      'achievementsAllowed': raLaunch['enabled'] == true,
      'achievementsConsoleId': binding.achievementsConsoleId,
      'preferredHardwareContext': core.preferredHardwareContext,
      'netplayButtonHidden': await LibretroNetplayService.loadButtonHidden(),
      if (netplay != null) 'netplay': netplay.toNativeMap(),
    };
    try {
      var result = await LibretroInternalBridge.launch(request);
      if (result['success'] != true &&
          result['code'] == 'LIBRETRO_HARDWARE_RENDER_FAILED' &&
          coreId == 'mednafen_psx_hw' &&
          core.preferredHardwareContext == LibretroHardwareContext.vulkan) {
        // Beetle PSX HW asked for Vulkan and the device could not be made
        // (MoltenVK, GPU features): one new session on its software renderer,
        // which never replaces textures (the HD page says so).
        _log.w('Beetle PSX HW: Vulkan unavailable (${result['message'] ?? ''}); relaunching with the software renderer');
        await raService.finishLaunch(raLaunch);
        raLaunch = await raService.prepareLaunch(engine: 'libretro', system: key,
          core: coreId, language: locale.toLanguageTag(), contentPath: romPath);
        result = await LibretroInternalBridge.launch(<String, Object?>{
          ...request,
          'raSessionId': raLaunch['raSessionId'],
          'achievementsAllowed': raLaunch['enabled'] == true,
          'preferredHardwareContext': LibretroHardwareContext.none,
          'lockedOptions': <String, String>{...core.lockedOptions, 'beetle_psx_hw_renderer': 'software'},
        });
      }
      if (result['success'] == true) {
        _log.i(
          'Embedded libretro running core=$coreId '
          '(${result['libraryName']} ${result['libraryVersion']}, '
          'renderer=${result['hardwareRendering']}) game=$romPath',
        );
        return LibretroLaunchOutcome(
          success: true,
          jitPairingExpired: jitPreparation.pairingExpired,
        );
      }
      final log = result['log'];
      await raService.finishLaunch(raLaunch);
      // A code arena prepared for a launch that did not start is not kept.
      if (jitPrepared) await LibretroInternalBridge.releaseJit();
      final details = <String>[
        'Core: $coreId',
        'Code: ${result['code'] ?? 'unknown'}',
        'Message: ${result['message'] ?? ''}',
        if (log is List && log.isNotEmpty) 'Log:\n${log.join('\n')}',
      ].join('\n');
      _log.e('Embedded libretro launch failed\n$details');
      // The core refused or stopped: a BIOS that only some games need
      // (Mega-CD, FDS, PC Engine CD, Neo Geo…) and that is not installed is
      // the first thing to put right, so it is named. Never checked before a
      // launch: such a file is not always indispensable.
      if (conditionalBiosFailureCodes.contains(result['code'])) {
        final missing = await _missingConditionalBios(
          system: key,
          romPath: romPath,
          coreId: coreId,
          systemDirectory: biosDirectory.path,
        );
        if (missing.isNotEmpty) {
          _log.w('Conditional BIOS missing for $romPath: ${missing.join(', ')}');
          return LibretroLaunchOutcome(
            success: false,
            errorCode: 'LIBRETRO_BIOS_CONDITIONAL_MISSING',
            technicalDetails: details,
            missingFiles: missing.join(', '),
          );
        }
      }
      return LibretroLaunchOutcome(
        success: false,
        errorCode: result['code']?.toString(),
        technicalDetails: details,
      );
    } catch (error) {
      await raService.finishLaunch(raLaunch);
      _log.e('Embedded libretro launch error: $error');
      return LibretroLaunchOutcome(success: false, technicalDetails: '$error');
    }
  }

  /// Native failure codes after which a missing conditional BIOS is looked
  /// for: the game reached the core, which refused it or stopped.
  static const Set<String> conditionalBiosFailureCodes = <String>{
    'LIBRETRO_GAME_REJECTED',
    'LIBRETRO_CORE_STOPPED',
  };

  /// Stored options of every core (`Config/*.json` `values`), as the BIOS
  /// checker reads them; empty when unreadable.
  static Future<Map<String, String>> _allStoredOptions() async {
    final options = <String, String>{};
    try {
      final directory = await configDirectory();
      if (!await directory.exists()) return options;
      final files = await directory
          .list(followLinks: false)
          .where((entity) => entity is File && entity.path.toLowerCase().endsWith('.json'))
          .toList();
      files.sort((a, b) => a.path.compareTo(b.path));
      for (final file in files) {
        try {
          final json = jsonDecode(await File(file.path).readAsString());
          final values = json is Map ? json['values'] : null;
          if (values is Map) {
            for (final entry in values.entries) {
              if (entry.value is String) options[entry.key.toString()] = entry.value as String;
            }
          }
        } catch (_) {}
      }
    } catch (error) {
      _log.w('Core options unreadable: $error');
    }
    return options;
  }

  static Future<List<String>> _missingConditionalBios({
    required String system,
    required String romPath,
    required String coreId,
    required String systemDirectory,
  }) async {
    try {
      return await missingConditionalBios(
        options: await _allStoredOptions(),
        catalog: await LibretroBiosCatalog.load(),
        system: system,
        romPath: romPath,
        coreId: coreId,
        systemDirectory: systemDirectory,
      );
    } catch (error) {
      // The catalogue is an aid for the message, never a reason to fail.
      _log.w('Conditional BIOS lookup failed: $error');
      return const <String>[];
    }
  }

  /// The BIOS files that only some games need (catalogue level
  /// `conditional`), that the game at [romPath] of [system] calls for with
  /// [coreId], and that are in none of the places this core reads them
  /// from. One line per file; the files of a group replace one another (one
  /// per region), so a group is missing only when none of them is there.
  @visibleForTesting
  static Future<List<String>> missingConditionalBios({
    required LibretroBiosCatalog catalog,
    required String system,
    required String romPath,
    required String coreId,
    required String systemDirectory,
    Map<String, String> options = const <String, String>{},
  }) async {
    final extension = path.extension(romPath).replaceFirst('.', '').toLowerCase();
    final systemKey = system.toLowerCase();
    final groups = <String, List<LibretroBiosEntry>>{};
    for (final entry in catalog.entries) {
      if (entry.level != LibretroBiosLevel.conditional || !entry.cores.contains(coreId)) continue;
      // The core option that selects another file closes this entry's gate.
      final gates = entry.optionGates.where((gate) => gate.core == coreId);
      if (gates.isNotEmpty && !gates.any((gate) => gate.all.every((c) => c.isOn(options)))) continue;
      final clauses = entry.condition?.games ?? const <LibretroBiosGameClause>[];
      final called = clauses.any((clause) =>
          clause.systems.contains(systemKey) && (clause.extensions.isEmpty || clause.extensions.contains(extension)));
      if (called) groups.putIfAbsent(entry.group ?? entry.id, () => <LibretroBiosEntry>[]).add(entry);
    }
    final missing = <String>[];
    for (final group in groups.values) {
      var found = false;
      final expected = <String>[];
      for (final entry in group) {
        final names = entry.coreNames[coreId] ?? entry.names;
        if (names.isNotEmpty) {
          // Named relative to the System folder the message points to.
          final inRoot = entry.locations.any((l) => l.subdirectory.isEmpty && !l.gameFolder);
          final sub = entry.locations.where((l) => l.subdirectory.isNotEmpty);
          expected.add(inRoot || sub.isEmpty ? names.first : '${sub.first.subdirectory.join('/')}/${names.first}');
        }
        for (final location in entry.locations) {
          final directory = location.gameFolder
              ? path.dirname(romPath)
              : path.joinAll(<String>[systemDirectory, ...location.subdirectory]);
          for (final name in names) {
            if (await File(path.join(directory, name)).exists()) {
              found = true;
              break;
            }
          }
          if (found) break;
        }
        if (found) break;
      }
      if (!found && expected.isNotEmpty) missing.add(expected.join(' / '));
    }
    return missing;
  }

  /// NeoStation's default layer of core options for this launch (applied
  /// by `LibretroCoreHost applyDefaults`, under any stored value and above
  /// the core's own default): the catalog defaults, plus for the 3DS core
  /// the system language matching the NeoStation language, only while
  /// `Config/Azahar.json` stores no `citra_language_value` — a choice made
  /// in the in-game menu or on the Nintendo 3DS page always wins. The
  /// other cores keep the catalog map as it is.
  static Future<Map<String, String>> _optionDefaultsFor(LibretroCore core, Locale locale) async {
    if (core.id != 'azahar') return core.optionDefaults;
    final stored = await _storedCoreOptions(_azaharLibraryName);
    if (stored.containsKey(Libretro3dsLanguage.optionKey)) return core.optionDefaults;
    return <String, String>{
      ...core.optionDefaults,
      Libretro3dsLanguage.optionKey: Libretro3dsLanguage.forAppLocale(locale),
    };
  }

  /// Options the native session stored for one core
  /// (`Config/<library>.json`, `{"values": {key: value}}`, read like
  /// LibretroCoreOptions does: non-string values ignored); empty when the
  /// file is absent or unreadable, which is also what the core would see.
  static Future<Map<String, String>> _storedCoreOptions(String libraryName) async {
    final file = File(path.join((await configDirectory()).path, '$libraryName.json'));
    try {
      if (!await file.exists()) return const <String, String>{};
      final json = jsonDecode(await file.readAsString());
      final values = json is Map ? json['values'] : null;
      if (values is! Map) return const <String, String>{};
      return <String, String>{
        for (final entry in values.entries)
          if (entry.value is String) entry.key.toString(): entry.value as String,
      };
    } catch (error) {
      _log.w('Core options ${file.path} unreadable: $error');
      return const <String, String>{};
    }
  }

  /// NeoStation's own Files-visible ROM folder, registered like any library
  /// folder so imported games appear in the usual playlists; one folder per
  /// system, named as the scanner knows it.
  static Future<Directory> importDirectoryFor(String systemFolder) async {
    final roms = await ConfigService.getDefaultIOSRomsFolder();
    return Directory(path.join(roms, LibretroCoreCatalog.importFolderFor(systemFolder)));
  }

  /// The registered library folders games of [systemFolder] can be imported
  /// into, in their registration order: those this device can open. A
  /// library keeps its own console folder: the first child whose name is
  /// the system's import folder ([LibretroCoreCatalog.importFolderFor], its
  /// id unless the scanner knows it under another name) or one of
  /// [folderAliases] (ignoring case), else a new `<root>/<import folder>`.
  static Future<List<LibretroImportLibrary>> importLibraries(
    String systemFolder, {
    required Iterable<String> registeredRoots,
    Iterable<String> folderAliases = const <String>[],
  }) async {
    final folder = LibretroCoreCatalog.importFolderFor(systemFolder);
    final names = <String>{
      folder,
      for (final alias in folderAliases)
        if (alias.trim().isNotEmpty) alias.trim().toLowerCase(),
    };
    final libraries = <LibretroImportLibrary>[];
    final seen = <String>{};
    for (final registered in registeredRoots) {
      if (registered.startsWith('content://')) continue;
      final root = path.normalize(registered);
      if (!seen.add(root) || !await Directory(root).exists()) continue;
      libraries.add(LibretroImportLibrary(root: root, directory: await _consoleDirectoryIn(root, folder, names)));
    }
    return libraries;
  }

  static Future<String> _consoleDirectoryIn(String root, String folder, Set<String> names) async {
    if (names.contains(path.basename(root).trim().toLowerCase())) return root;
    try {
      await for (final entity in Directory(root).list(followLinks: false)) {
        if (entity is Directory && names.contains(path.basename(entity.path).trim().toLowerCase())) {
          return entity.path;
        }
      }
    } on FileSystemException catch (error) {
      _log.w('Library folder $root unreadable: $error');
    }
    return path.join(root, folder);
  }

  /// Imports games for a system folder. The picker offers only the formats
  /// the system's cores open and the library scanner indexes for it
  /// ([systemExtensions], else the extensions the database lists for the
  /// system): a copied file the scanner ignores would never appear.
  ///
  /// Games go to [library] (see [importLibraries]); without one, to
  /// NeoStation's own `roms` folder ([LibretroImportResult.createdLibraryRoot]).
  /// A picked file already in the destination with the same name and size is
  /// not copied again ([LibretroImportResult.alreadyPresent]); one with the
  /// same name and another size is copied as "name (2).ext".
  static Future<LibretroImportResult> importGames(
    String systemFolder, {
    Iterable<String>? systemExtensions,
    LibretroImportLibrary? library,
  }) => StorageImportActivity.run(() async {
    final folder = systemFolder.toLowerCase();
    final indexed = systemExtensions ?? await _indexedExtensions(folder);
    final extensions = LibretroCoreCatalog.importExtensionsFor(folder, indexed: indexed).toList()..sort();
    if (extensions.isEmpty) {
      return LibretroImportResult(imported: 0, rejected: 0, systemFolder: folder, noImportableType: true);
    }
    final selection = await FilePicker.pickFiles(
      allowMultiple: true,
      type: FileType.custom,
      allowedExtensions: extensions,
      withData: false,
      lockParentWindow: true,
    );
    if (selection == null) {
      return LibretroImportResult(imported: 0, rejected: 0, systemFolder: folder);
    }
    final destination = library != null ? Directory(library.directory) : await importDirectoryFor(folder);
    await destination.create(recursive: true);
    var imported = 0;
    var rejected = 0;
    var alreadyPresent = 0;
    final importedPaths = <String>[];
    final rejectedFiles = <LibretroRejectedFile>[];
    final missingTracks = <LibretroMissingTracks>[];
    final uncopiedTracks = <LibretroMissingTracks>[];
    // Picked path -> length its import verified (docs/storage-audit-cleanup.md § 4).
    final verifiedCopies = <String, int>{};
    for (final file in selection.files) {
      final source = file.path;
      final extension = path.extension(file.name).replaceFirst('.', '').toLowerCase();
      if (source == null) {
        rejected++;
        rejectedFiles.add(LibretroRejectedFile(file.name, LibretroRejectReason.unreadable));
        continue;
      }
      if (!extensions.contains(extension)) {
        rejected++;
        rejectedFiles.add(LibretroRejectedFile(file.name, LibretroRejectReason.wrongType));
        continue;
      }
      try {
        final sourceLength = await File(source).length();
        final existing = File(path.join(destination.path, file.name));
        if (await existing.exists() && await existing.length() == sourceLength) {
          alreadyPresent++;
          continue;
        }
        final target = await _uniqueDestination(destination, file.name);
        final copied = await File(source).copy(target.path);
        final length = await copied.length();
        if (length == 0 || length != sourceLength) {
          await copied.delete();
          rejected++;
          rejectedFiles.add(LibretroRejectedFile(
              file.name, sourceLength == 0 ? LibretroRejectReason.empty : LibretroRejectReason.noSpace));
          continue;
        }
        imported++;
        importedPaths.add(copied.path);
        if (extension == 'cue' || extension == 'm3u') {
          try {
            final tracks = await copyReferencedTracks(File(source), destination);
            if (tracks.missing.isNotEmpty) {
              missingTracks.add(LibretroMissingTracks(file.name, tracks.missing));
            }
            if (tracks.uncopied.isNotEmpty) {
              uncopiedTracks.add(LibretroMissingTracks(file.name, tracks.uncopied));
            }
          } catch (error) {
            // The sheet is in the library: it counts once, as imported.
            _log.w('Libretro import could not read the tracks of ${file.name}: $error');
            missingTracks.add(LibretroMissingTracks(file.name, const <String>[]));
          }
        }
        // The sheet itself is verified, and its tracks were looked for next
        // to it: the picker's copy is not read again (as before, whatever
        // the tracks turned out to be).
        verifiedCopies[source] = length;
      } catch (error) {
        _log.w('Libretro import rejected ${file.name}: $error');
        rejected++;
        rejectedFiles.add(LibretroRejectedFile(file.name, classifyCopyError(error)));
      }
    }
    // Once every pick is handled (a cue sheet reads its tracks from the
    // picker's folder), the copies of the verified imports are not read again.
    for (final copy in verifiedCopies.entries) {
      await StoragePickerCopies.discardAfterVerifiedImport(copy.key, expectedLength: copy.value);
    }
    return LibretroImportResult(
      imported: imported,
      rejected: rejected,
      alreadyPresent: alreadyPresent,
      importedPaths: importedPaths,
      systemFolder: folder,
      createdLibraryRoot: library == null ? destination.parent.path : null,
      rejectedFiles: rejectedFiles,
      missingTracks: missingTracks,
      uncopiedTracks: uncopiedTracks,
      acceptedExtensions: extensions,
    );
  });

  static int? _osCode(Object error) => error is FileSystemException ? error.osError?.errorCode : null;

  static bool _isNoSpace(Object error) => _osCode(error) == 28;

  static bool _isUnreadable(Object error) =>
      error is PathNotFoundException || error is PathAccessException || const <int>{1, 2, 13}.contains(_osCode(error));

  /// The reason a copy attempt that threw is reported with.
  @visibleForTesting
  static LibretroRejectReason classifyCopyError(Object error) {
    if (_isNoSpace(error)) return LibretroRejectReason.noSpace;
    if (_isUnreadable(error)) return LibretroRejectReason.unreadable;
    return LibretroRejectReason.copyFailed;
  }

  /// Locale key of the sentence naming the cause of [error] when it is a
  /// known one (folder access lost, no space left, source unreadable); null
  /// otherwise, then the raw text is the last resort.
  static String? knownFailureKey(Object error) {
    if (error is ExternalFolderAccessException) return 'importErrorFolderAccess';
    if (_isNoSpace(error)) return 'importErrorNoSpace';
    final code = _osCode(error);
    if (error is PathNotFoundException || code == 2) return null;
    if (error is PathAccessException || code == 1 || code == 13) {
      final target = error is FileSystemException ? error.path : null;
      final message = error is FileSystemException ? error.message.toLowerCase() : '';
      final known = target != null && target.isNotEmpty;
      if (message.contains('directory listing') ||
          (known && FileSystemEntity.typeSync(target) == FileSystemEntityType.directory)) {
        return 'importErrorFolderAccess';
      }
      if (known && FileSystemEntity.typeSync(target) == FileSystemEntityType.file) {
        return 'importErrorUnreadable';
      }
    }
    return null;
  }

  /// [importGames] for a system model: its canonical folder and the
  /// extensions it carries from the database.
  static Future<LibretroImportResult> importGamesForSystem(SystemModel system, {LibretroImportLibrary? library}) =>
      importGames(
        systemKey(system),
        systemExtensions: system.extensions.isEmpty ? null : system.extensions,
        library: library,
      );

  /// Imports games for one of the embedded consoles, even before it has any
  /// game: into [system] when the caller resolved it (from the provider's
  /// available systems), else into the console's import system.
  static Future<LibretroImportResult> importGamesForConsole(
    String console, {
    SystemModel? system,
    LibretroImportLibrary? library,
  }) async {
    final descriptor = LibretroCoreCatalog.consoles[console];
    if (descriptor == null) return const LibretroImportResult(imported: 0, rejected: 0);
    if (system != null) return importGamesForSystem(system, library: library);
    return importGames(descriptor.importSystem, library: library);
  }

  /// Extensions the scanner indexes for a system id (from its
  /// `assets/systems` definition, synced into the database); null when they
  /// cannot be read, in which case the picker keeps every core format.
  static Future<Set<String>?> _indexedExtensions(String systemId) async {
    try {
      final extensions = await SystemRepository.getExtensionsForSystem(systemId);
      return extensions.isEmpty ? null : extensions;
    } catch (error) {
      _log.w('Indexed extensions unavailable for $systemId: $error');
      return null;
    }
  }

  /// A cue sheet or playlist only works with the files it names; copy those
  /// that sit next to the picked file when the picker granted access. Returns
  /// the names that are not next to the sheet (missing) and those that are
  /// but could not be copied (uncopied).
  @visibleForTesting
  static Future<LibretroTrackCopy> copyReferencedTracks(File descriptor, Directory destination) async {
    final lines = await descriptor.readAsLines();
    final pattern = RegExp(r'FILE\s+"([^"]+)"', caseSensitive: false);
    final names = <String>{
      for (final line in lines)
        ...pattern.allMatches(line).map((match) => match.group(1)!),
      if (path.extension(descriptor.path).toLowerCase() == '.m3u')
        ...lines.map((line) => line.trim()).where((line) => line.isNotEmpty && !line.startsWith('#')),
    };
    final missing = <String>[];
    final uncopied = <String>[];
    for (final name in names) {
      final source = File(path.join(descriptor.parent.path, name));
      final target = File(path.join(destination.path, path.basename(name)));
      if (await target.exists()) continue;
      try {
        if (await source.exists()) {
          await source.copy(target.path);
        } else {
          missing.add(path.basename(name));
        }
      } catch (error) {
        _log.w('Libretro import could not copy the track $name: $error');
        uncopied.add(path.basename(name));
      }
    }
    return LibretroTrackCopy(missing: missing, uncopied: uncopied);
  }

  static Future<File> _uniqueDestination(Directory directory, String name) async {
    final base = path.basenameWithoutExtension(name);
    final extension = path.extension(name);
    var candidate = File(path.join(directory.path, name));
    var index = 2;
    while (await candidate.exists()) {
      candidate = File(path.join(directory.path, '$base ($index)$extension'));
      index++;
    }
    return candidate;
  }

  /// Copies RetroArch's `saves`, `states` and `system` folders (up to 8 levels
  /// deep) and any known BIOS files placed in nested subfolders (up to 10
  /// levels deep) from a folder the user picks. Existing RewindBox files are
  /// kept; source files are only read.
  static Future<LibretroRetroArchCopy?> copyRetroArchData() => StorageImportActivity.run(() async {
    final picked = await ExternalFolderAccess.pickAndActivateFolder(key: _retroArchImportKey);
    if (picked == null) return null;
    await ensureLayout();
    final root = Directory(picked);
    final saves = await _findFolder(root, 'saves');
    final states = await _findFolder(root, 'states');
    final system = await _findFolder(root, 'system');
    final systemDir = await systemDirectory();
    final savesCopy = saves == null ? const _TreeCopy() : await _copyTree(saves, await savesDirectory());
    final statesCopy = states == null ? const _TreeCopy() : await _copyTree(states, await statesDirectory());
    final systemCopy = system == null ? const _TreeCopy() : await _copyTree(system, systemDir);
    final looseBiosCopy = await _copyKnownBiosFromSubfolders(
      root,
      systemDir,
      skipDirectory: system,
    );
    final all = <_TreeCopy>[savesCopy, statesCopy, systemCopy, looseBiosCopy];
    final looseFound =
        looseBiosCopy.copied > 0 || looseBiosCopy.present > 0 || looseBiosCopy.skipped.isNotEmpty;
    return LibretroRetroArchCopy(
      saves: savesCopy.copied,
      states: statesCopy.copied,
      system: systemCopy.copied + looseBiosCopy.copied,
      emulator3dsFolder: await holds3dsUserFolder(root),
      alreadyPresent: all.fold(0, (sum, copy) => sum + copy.present),
      skipped: all.fold(0, (sum, copy) => sum + copy.skipped.length),
      skippedNames: <String>[for (final copy in all) ...copy.skipped].take(3).toList(),
      foundFolders:
          <Directory?>[saves, states, system].where((folder) => folder != null).length +
          (system == null && looseFound ? 1 : 0),
      folderName: path.basename(path.normalize(picked)),
    );
  });

  /// Scans [root] across nested subfolders (up to [maxDepth] levels) for any
  /// BIOS file listed in [LibretroBiosCatalog] and copies each match into its
  /// canonical location under [systemDestination], without overwriting
  /// existing files.
  @visibleForTesting
  static Future<({int copied, int present, List<String> skipped})> copyKnownBiosFromSubfolders(
    Directory root,
    Directory systemDestination, {
    LibretroBiosCatalog? catalog,
    Directory? skipDirectory,
    int maxDepth = 10,
    int maxEntries = 20000,
  }) async {
    final result = await _copyKnownBiosFromSubfolders(
      root,
      systemDestination,
      catalog: catalog,
      skipDirectory: skipDirectory,
      maxDepth: maxDepth,
      maxEntries: maxEntries,
    );
    return (copied: result.copied, present: result.present, skipped: result.skipped);
  }

  static const Set<String> _biosScanPrunedFolders = <String>{
    'sdmc',
    'nintendo 3ds',
    '__macosx',
    '.git',
    'shaders',
    'cache',
    'states',
    'saves',
    'screenshots',
    'log',
    'logs',
  };

  static Future<_TreeCopy> _copyKnownBiosFromSubfolders(
    Directory root,
    Directory systemDestination, {
    LibretroBiosCatalog? catalog,
    Directory? skipDirectory,
    int maxDepth = 10,
    int maxEntries = 20000,
  }) async {
    final LibretroBiosCatalog resolvedCatalog;
    if (catalog != null) {
      resolvedCatalog = catalog;
    } else {
      try {
        resolvedCatalog = await LibretroBiosCatalog.load();
      } catch (error) {
        _log.w('BIOS subfolder scan skipped (catalog unavailable): $error');
        return const _TreeCopy();
      }
    }
    final knownByLowerName = <String, List<String>>{};
    for (final entry in resolvedCatalog.entries) {
      if (entry.level == LibretroBiosLevel.bundled) continue;
      LibretroBiosLocation? systemLocation;
      for (final loc in entry.locations) {
        if (!loc.gameFolder && !entry.crcIgnoredLocations.contains(loc)) {
          systemLocation = loc;
          break;
        }
      }
      if (systemLocation == null) {
        for (final loc in entry.locations) {
          if (!loc.gameFolder) {
            systemLocation = loc;
            break;
          }
        }
      }
      if (systemLocation == null) continue;
      for (final name in entry.allNames()) {
        knownByLowerName.putIfAbsent(
          name.toLowerCase(),
          () => <String>[...systemLocation!.subdirectory, name],
        );
      }
    }
    if (knownByLowerName.isEmpty) return const _TreeCopy();

    final skipNorm = skipDirectory == null ? null : path.normalize(skipDirectory.path).toLowerCase();
    var copied = 0;
    var present = 0;
    var seenEntries = 0;
    final skipped = <String>[];

    Future<void> visit(Directory dir, int depth) async {
      if (seenEntries >= maxEntries) return;
      if (skipNorm != null && path.normalize(dir.path).toLowerCase() == skipNorm) return;
      final List<FileSystemEntity> children;
      try {
        children = await dir.list(followLinks: false).toList();
      } catch (error) {
        _log.w('BIOS subfolder scan skipped ${dir.path}: $error');
        return;
      }
      for (final entity in children) {
        if (++seenEntries > maxEntries) return;
        final base = path.basename(entity.path);
        if (base.isEmpty || base.startsWith('.')) continue;
        if (entity is Link) continue;
        if (entity is Directory) {
          if (_biosScanPrunedFolders.contains(base.toLowerCase())) continue;
          if (depth < maxDepth) {
            await visit(entity, depth + 1);
          }
          continue;
        }
        if (entity is! File) continue;
        final targetSegments = knownByLowerName[base.toLowerCase()];
        if (targetSegments == null) continue;
        final relative = path.relative(entity.path, from: root.path);
        final target = File(path.joinAll(<String>[systemDestination.path, ...targetSegments]));
        try {
          if (await target.exists()) {
            present++;
            continue;
          }
          final length = await entity.length();
          if (length == 0 || length > _maxSystemFileBytes) {
            skipped.add(relative);
            continue;
          }
          await target.parent.create(recursive: true);
          await entity.copy(target.path);
          copied++;
        } catch (error) {
          _log.w('BIOS subfolder copy skipped $relative: $error');
          skipped.add(relative);
        }
      }
    }

    await visit(root, 1);
    return _TreeCopy(copied: copied, present: present, skipped: skipped);
  }

  /// Whether [root] is, or holds within two levels, the user folder of a
  /// Nintendo 3DS emulator (Azahar, Citra, Lime3DS): a `nand` or `sysdata`
  /// folder. That layout is read by the 3DS import
  /// (`Libretro3dsSystemDataService`), not by [copyRetroArchData].
  @visibleForTesting
  static Future<bool> holds3dsUserFolder(Directory root) async =>
      await _findFolder(root, 'nand', depth: 2) != null || await _findFolder(root, 'sysdata', depth: 2) != null;

  static Future<Directory?> _findFolder(Directory root, String name, {int depth = 8}) async {
    if (path.basename(root.path).toLowerCase() == name) return root;
    if (depth == 0) return null;
    try {
      final children = await root.list(followLinks: false).where((entry) => entry is Directory).cast<Directory>().toList();
      for (final child in children) {
        if (path.basename(child.path).toLowerCase() == name) return child;
      }
      for (final child in children) {
        final found = await _findFolder(child, name, depth: depth - 1);
        if (found != null) return found;
      }
    } catch (error) {
      _log.w('RetroArch folder scan skipped ${root.path}: $error');
    }
    return null;
  }

  static Future<_TreeCopy> _copyTree(Directory source, Directory destination) async {
    var copied = 0;
    var present = 0;
    final skipped = <String>[];
    await for (final entity in source.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final relative = path.relative(entity.path, from: source.path);
      if (relative.split(path.separator).any((part) => part.startsWith('.'))) continue;
      final target = File(path.join(destination.path, relative));
      try {
        if (await target.exists()) {
          present++;
          continue;
        }
        if (await entity.length() > _maxSystemFileBytes) {
          skipped.add(relative);
          continue;
        }
        await target.parent.create(recursive: true);
        await entity.copy(target.path);
        copied++;
      } catch (error) {
        _log.w('RetroArch copy skipped $relative: $error');
        skipped.add(relative);
      }
    }
    return _TreeCopy(copied: copied, present: present, skipped: skipped);
  }
}

class _TreeCopy {
  const _TreeCopy({this.copied = 0, this.present = 0, this.skipped = const <String>[]});

  final int copied;
  final int present;
  final List<String> skipped;
}

/// Sentences shown to the user after an import or a library move: what was
/// refused, and why. Texts come from [LibretroLocale].
abstract final class LibretroImportMessages {
  static const int _maxLines = 3;

  static String _reasonText(Locale locale, LibretroRejectReason reason, List<String> extensions) => switch (reason) {
        LibretroRejectReason.wrongType => LibretroLocale.format(locale, 'importRejectWrongType', {
            'extensions': extensions.map((extension) => '.$extension').join(', '),
          }),
        LibretroRejectReason.unreadable => LibretroLocale.format(locale, 'importRejectUnreadable', const {}),
        LibretroRejectReason.noSpace => LibretroLocale.format(locale, 'importRejectNoSpace', const {}),
        LibretroRejectReason.copyFailed => LibretroLocale.format(locale, 'importRejectCopyFailed', const {}),
        LibretroRejectReason.empty => LibretroLocale.format(locale, 'importRejectEmpty', const {}),
      };

  static List<String> _lines(Locale locale, List<String> lines) => <String>[
        ...lines.take(_maxLines),
        if (lines.length > _maxLines) LibretroLocale.format(locale, 'importAndMore', {'count': lines.length - _maxLines}),
      ];

  /// Notices about what was not imported, one per entry: the console cannot
  /// import, rejected files with their cause, cue sheets missing tracks.
  static List<String> forImport(Locale locale, LibretroImportResult result) {
    final notices = <String>[];
    if (result.noImportableType) {
      notices.add(LibretroLocale.format(locale, 'importNoExtensions', const {}));
    }
    if (result.rejected > 0) {
      if (result.rejectedFiles.isEmpty) {
        notices.add(LibretroLocale.format(locale, 'gamesRejected', const {}));
      } else {
        notices.add(<String>[
          LibretroLocale.format(locale, 'importRejectedHeader', {'count': result.rejected}),
          ..._lines(locale, <String>[
            for (final file in result.rejectedFiles)
              '${file.name} — ${_reasonText(locale, file.reason, result.acceptedExtensions)}',
          ]),
        ].join('\n'));
      }
    }
    for (final tracks in result.missingTracks.take(_maxLines)) {
      notices.add(
        tracks.files.isEmpty
            ? LibretroLocale.format(locale, 'importTracksUnreadable', {'name': tracks.name})
            : LibretroLocale.format(locale, 'importMissingTracks', {
                'name': tracks.name,
                'files': tracks.files.take(5).join(', ') + (tracks.files.length > 5 ? ', …' : ''),
              }),
      );
    }
    for (final tracks in result.uncopiedTracks.take(_maxLines)) {
      notices.add(LibretroLocale.format(locale, 'importTracksNotCopied', {
        'file': tracks.name,
        'tracks': tracks.files.take(5).join(', ') + (tracks.files.length > 5 ? ', …' : ''),
      }));
    }
    return notices;
  }

  /// The notice after "Copy RetroArch saves and BIOS" (the 3DS-folder case
  /// stays with the caller).
  static String forRetroArch(Locale locale, LibretroRetroArchCopy copy) {
    final lines = <String>[];
    if (copy.total > 0) {
      lines.add(LibretroLocale.format(locale, 'retroArchImported', {
        'saves': copy.saves,
        'states': copy.states,
        'system': copy.system,
      }));
    } else if (copy.foundFolders == 0 && copy.alreadyPresent == 0 && copy.skipped == 0 && copy.folderName.isNotEmpty) {
      lines.add(LibretroLocale.format(locale, 'retroArchNothingFolder', {'folder': copy.folderName}));
    } else if (copy.alreadyPresent == 0 && copy.skipped == 0) {
      lines.add(LibretroLocale.format(locale, 'retroArchNothing', const {}));
    }
    if (copy.alreadyPresent > 0) {
      lines.add(LibretroLocale.format(locale, 'retroArchPresent', {'count': copy.alreadyPresent}));
    }
    if (copy.skipped > 0) {
      lines.add(LibretroLocale.format(locale, 'retroArchSkipped', {
        'count': copy.skipped,
        'names': copy.skippedNames.join(', ') + (copy.skipped > copy.skippedNames.length ? ', …' : ''),
      }));
    }
    return lines.join('\n');
  }

  /// The sentence for a failed import or library action: the known cause
  /// when there is one, else [fallbackKey] with the raw error.
  static String failure(Locale locale, Object error, {String fallbackKey = 'importFailed'}) {
    LoggerService.instance.e('Import or library action failed: $error', error: error);
    if (error is ExternalFolderAccessException) {
      return LibraryLinkLocale.failureFor(LibraryLinkLocale.languageOf(locale), error);
    }
    final key = LibretroInternalService.knownFailureKey(error);
    return key != null
        ? LibretroLocale.format(locale, key, const {})
        : LibretroLocale.format(locale, fallbackKey, {'error': error});
  }

  /// The notice after a library move.
  static String forMove(Locale locale, RomLibraryMove move, String source) {
    if (move.ownLibrary) return LibretroLocale.format(locale, 'libraryMoveOwn', const {});
    if (move.total == 0) {
      final examples = NeoStationRomLibrary.exampleFolders().map((name) => '“$name”').join(', ');
      final lines = <String>[
        LibretroLocale.format(locale, 'libraryMoveNoConsole', {'folder': source, 'examples': examples}),
        if (move.unrecognisedFolders.isNotEmpty)
          LibretroLocale.format(locale, 'libraryMoveUnrecognised', {
            'folders': move.unrecognisedFolders.take(5).map((name) => '“$name”').join(', ') +
                (move.unrecognisedFolders.length > 5 ? ', …' : ''),
          }),
      ];
      return lines.join('\n');
    }
    final head = LibretroLocale.format(locale, 'libraryMoved', {
      'moved': move.moved + move.notRemoved,
      'kept': move.alreadyPresent,
      'failed': move.failed,
    });
    if (move.failures.isEmpty) return head;
    String reason(RomLibraryFailureReason value) => LibretroLocale.format(locale, switch (value) {
          RomLibraryFailureReason.icloud => 'libraryFailIcloud',
          RomLibraryFailureReason.sizeMismatch => 'libraryFailSize',
          RomLibraryFailureReason.copyError => 'libraryFailCopy',
          RomLibraryFailureReason.notRemoved => 'libraryFailNotRemoved',
        }, const {});
    return <String>[
      head,
      ..._lines(locale, <String>[for (final failure in move.failures) '${failure.name} — ${reason(failure.reason)}']),
    ].join('\n');
  }
}

/// Outcome of the libretro JIT preparation that runs before a launch
/// ([LibretroInternalService._prepareJit]): [detail] names the step that
/// stopped it (`RB_JIT_VPN code: message`, `RB_JIT_NO_PAIRING: ...`, the
/// native transaction's code and facts), empty when it succeeded or did not
/// run. The launch request carries it as `jitPreparation`.
class LibretroJitPreparation {
  const LibretroJitPreparation.succeeded()
      : success = true,
        detail = '',
        pairingExpired = false;
  const LibretroJitPreparation.notRun()
      : success = false,
        detail = '',
        pairingExpired = false;
  const LibretroJitPreparation.failed(this.detail, {this.pairingExpired = false})
      : success = false;

  final bool success;
  final String detail;
  final bool pairingExpired;
}
