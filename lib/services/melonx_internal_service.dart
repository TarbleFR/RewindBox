import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:stikjit_bridge/stikjit_bridge.dart';
import 'package:neostation/l10n/pairing_file_locale.dart';

import 'config_service.dart';
import 'pairing_file_service.dart';
import 'melonx_launch_diagnostics.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/services/enhancements/adapters/melonx_enhancement_adapter.dart';
import 'package:neostation/services/enhancements/enhancement_adapter.dart';
import 'package:neostation/services/enhancements/enhancement_models.dart';
import 'package:neostation/services/enhancements/enhancement_service.dart';
import 'package:neostation/services/melonx_mods_service.dart';

import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

/// Nintendo Switch runs only inside RewindBox. No external URL, shortcut,
/// app discovery, or title-only substitution is accepted at this boundary.
abstract final class MelonxInternalService {
  static const channel = MethodChannel('neostation/melonx_internal');
  static const gameExtensions = {'nsp', 'xci', 'nro', 'nso'};
  static const _jit = MethodChannel('neostation/melonx_jit');
  static bool _launching = false;
  static final libraryEditing = ValueNotifier(false);
  static bool get _editing => libraryEditing.value;
  static bool _diagnosticsInstalled = false;
  static final StreamController<Map<String, dynamic>> _sessionEvents =
      StreamController<Map<String, dynamic>>.broadcast();

  /// Emits once a native MeloNX session finishes teardown and donor retirement.
  static Stream<Map<String, dynamic>> get sessionEvents {
    _installDiagnostics();
    return _sessionEvents.stream;
  }

  /// A run returned while its native host stayed active: guest resources may
  /// still be in use. No engine starts until RewindBox restarts (never cleared).
  static bool engineQuarantined = false;

  /// MeloNX's JIT transaction cannot be done again in this process: no
  /// embedded engine starts until RewindBox restarts (never cleared).
  static bool jitRestartRequired = false;

  /// The last session could not give back MeloNX's donated memory (its
  /// allocations were still live, or the engine had not stopped). Only a
  /// Switch session is refused, and only until the native side proves the
  /// donor released ([refreshSessionQuarantine], which retries it).
  static bool donorRetained = false;

  /// Any of the three: the Switch engine cannot start now.
  static bool get nativeQuarantined => engineQuarantined || jitRestartRequired || donorRetained;
  static set nativeQuarantined(bool value) {
    engineQuarantined = value;
    jitRestartRequired = value;
    donorRetained = value;
  }

  /// Whether a launch of this system must be refused now. A retained donor
  /// concerns MeloNX only: its region and donor processes are MeloNX's own (the
  /// "MeloNX RAM" extension, not NeoSwap's ".neoswapdonor" ones) and no other
  /// engine reads them.
  static bool blocksLaunch({required bool switchSystem}) =>
      engineQuarantined || jitRestartRequired || (switchSystem && donorRetained);

  static void _installDiagnostics() {
    if (_diagnosticsInstalled) return;
    _diagnosticsInstalled = true;
    channel.setMethodCallHandler((call) async {
      if (call.method == 'sessionEnded') {
        final arguments = call.arguments;
        _sessionEvents.add(
          arguments is Map
              ? Map<String, dynamic>.from(arguments)
              : const <String, dynamic>{'reason': 'closed'},
        );
        return null;
      }
      if (call.method == 'saveGameGraphics' && call.arguments is Map) {
        final values = Map<String, dynamic>.from(call.arguments as Map);
        final game = values['gamePath'];
        final settings = values['settings'];
        if (game is! String || !path.isAbsolute(game) || settings is! Map) {
          throw const FormatException('Invalid per-game graphics request');
        }
        await saveGraphics(game, Map<String, dynamic>.from(settings));
        return true;
      }
      if (const {
        'inGameEnhancementsLoad',
        'inGameEnhancementsToggle',
        'inGameEnhancementsRestore',
        'inGameModsList',
        'inGameModsToggle',
      }.contains(call.method)) {
        final args = call.arguments is Map
            ? Map<String, dynamic>.from(call.arguments as Map)
            : <String, dynamic>{};
        return await handleInGameMenuCall(call.method, args);
      }
      if (call.method == 'launchDiagnostic'  && call.arguments is Map) {
        final event = Map<String, dynamic>.from(call.arguments as Map);
        // A retained donor refuses the next Switch session until the native side
        // proves it released (refreshSessionQuarantine retries it).
        if (event['stage'] == 'memory' && event['status'] == 'retained') {
          donorRetained = true;
        }
        MelonxLaunchDiagnostics.record(
          event['stage']?.toString() ?? 'native',
          event['status']?.toString() ?? 'unknown',
          event,
        );
      }
    });
  }

  /// A run can return while its native resources stay retained (failed or
  /// unproven teardown). The native side retires a retained donor again and
  /// answers with its proof: whether a host stayed active (engineQuarantined,
  /// never cleared before RewindBox restarts) and the donor's state after that
  /// attempt. Only that answer clears [donorRetained]; an unknown, refused or
  /// busy answer never clears a known restriction.
  static Future<bool> refreshSessionQuarantine() async {
    try {
      final answer = await channel.invokeMethod<Object?>('releaseRetainedSession');
      if (answer is Map) {
        if (answer['engineQuarantined'] == true) engineQuarantined = true;
        final donorState = answer['donorState']?.toString();
        if (answer['busy'] != true && answer['engineQuarantined'] == false && donorState != null) {
          final wasRetained = donorRetained;
          donorRetained = donorState == 'retained';
          if (wasRetained && !donorRetained) {
            MelonxLaunchDiagnostics.record('memory', 'retainedCleared', {'donorState': donorState});
          }
        } else if (donorState == 'retained') {
          donorRetained = true;
        }
      }
    } on PlatformException {
      // Keep the current state.
    } on MissingPluginException {
      // Keep the current state.
    }
    return nativeQuarantined;
  }

  /// Holds the native launch gate while files used by the engine are changed.
  /// Unknown/native-error states fail closed, including a pending JIT launch.
  static Future<T> editLibrary<T>(Future<T> Function() operation) async {
    if (_editing || _launching) throw StateError('libraryBusy');
    libraryEditing.value = true;
    var acquired = false;
    try {
      acquired =
          await channel.invokeMethod<bool>('beginLibraryMutation') == true;
      if (!acquired) throw StateError('libraryBusy');
      return await operation();
    } finally {
      try {
        if (acquired) await channel.invokeMethod<void>('endLibraryMutation');
      } finally {
        libraryEditing.value = false;
      }
    }
  }

  static Future<Directory> rootDirectory() async {
    final documents = await getApplicationDocumentsDirectory();
    final root = Directory(path.join(documents.path, 'MeloNX'));
    await root.create(recursive: true);
    return root;
  }

  /// Tells an engine already loaded in this process that the Switch profile
  /// file changed. It never loads the engine and never fails: an engine
  /// without the operation, or none loaded, reads the file at the next launch.
  static Future<void> refreshProfiles() async {
    try {
      await channel.invokeMethod<Object?>('refreshProfiles');
    } on Object {
      // The next launch reads the file.
    }
  }

  static Future<Map<String, dynamic>> content(
    String method, {
    String? filePath,
    String? titleId,
    String? expandedPath,
    bool loadedOnly = false,
  }) async {
    _installDiagnostics();
    final report = await channel.invokeMapMethod<String, dynamic>(method, {
      'path': filePath ?? '',
      if (loadedOnly) 'loadedOnly': true,
      if (titleId != null) 'titleId': titleId,
      if (expandedPath != null) 'expandedPath': expandedPath,
    });
    if (report == null) throw StateError('Missing MeloNX content response');
    if (report['success'] != true)
      throw MelonxContentException(
        report['errorCode']?.toString() ?? 'failed',
        report['diagnostic']?.toString() ?? 'MeloNX content failed',
        nativeType: report['error']?.toString(),
      );
    return report;
  }

  static String _graphicsKey(String gamePath) =>
      'rewindbox.melonx.graphics.${path.normalize(gamePath).split('/Documents/').last}';

  /// Per-game graphics choices are also kept in Documents. An update that
  /// moves the app to a new container keeps Documents (library, caches,
  /// saves) but can start with empty preferences: build 586, 28 October 2026,
  /// launched Hogwarts Legacy at 1.0 right after the update although it was
  /// set to 0.75 under build 585.
  static Future<File?> Function() durableGraphicsFile = () async =>
      Platform.isIOS
          ? File(path.join((await rootDirectory()).path, 'rewindbox-graphics.json'))
          : null;

  static Future<Map<String, dynamic>> _durableGraphics(File? file) async {
    try {
      if (file == null || !await file.exists()) return {};
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map ? Map<String, dynamic>.from(decoded) : {};
    } on Object {
      return {};
    }
  }

  static Future<void> _keepDurableGraphics(String key, String text) async {
    try {
      final file = await durableGraphicsFile();
      if (file == null) return;
      final all = await _durableGraphics(file);
      if (all[key] == text) return;
      all[key] = text;
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(jsonEncode(all), flush: true);
      await temporary.rename(file.path);
    } on Object {
      // The preference is the primary copy; Documents only backs it up.
    }
  }

  /// The game's graphics as the player chose them. For a launch
  /// ([forLaunch]), an FPS code that is on for the build that runs also sets
  /// the engine's refresh (`vsyncFps`, only for an engine that takes it; see
  /// MelonxEnhancementAdapter.launchRefresh). That key is never stored: off,
  /// the player's VSync choice applies again.
  static Future<Map<String, dynamic>> graphicsForGame(
    String gamePath, {
    bool forLaunch = false,
    String? verifiedTitleId,
    bool loadedOnly = false,
  }) async {
    final settings = Map<String, dynamic>.from(await _storedGraphics(
      gamePath,
      verifiedTitleId: verifiedTitleId,
      loadedOnly: loadedOnly,
    ))
      ..remove(MelonxEnhancementAdapter.refreshKey);
    if (!forLaunch) return settings;
    final refresh = await engineRefresh(gamePath);
    if (refresh != null) {
      MelonxLaunchDiagnostics.record('graphics', 'engineRefresh', {
        'diagnostic': 'an FPS code is on for the installed build: engine refresh $refresh Hz (vsyncFps)',
      });
      return {...settings, MelonxEnhancementAdapter.refreshKey: refresh};
    }
    final rawTarget = settings['targetFps'];
    if (rawTarget is int &&
        rawTarget >= MelonxEnhancementAdapter.minRefresh &&
        rawTarget <= MelonxEnhancementAdapter.maxRefresh &&
        await engineTakesRefresh()) {
      MelonxLaunchDiagnostics.record('graphics', 'targetFps', {
        'diagnostic': 'player target frame rate: engine refresh $rawTarget Hz (vsyncFps)',
      });
      return {...settings, MelonxEnhancementAdapter.refreshKey: rawTarget};
    }
    return settings;
  }

  /// The engine refresh of a launch (tests replace it).
  static Future<int?> Function(String gamePath) engineRefresh = MelonxEnhancementAdapter.launchRefresh;

  /// Whether the embedded engine accepts `vsyncFps` (tests replace it).
  static Future<bool> Function() engineTakesRefresh = MelonxEnhancementAdapter.engineTakesRefresh;

  /// Handles live in-game menu calls for the unified Cheats & Enhancements
  /// catalogue and installed local mods over `neostation/melonx_internal`.
  @visibleForTesting
  static Future<Map<String, dynamic>> handleInGameMenuCall(
    String method,
    Map<String, dynamic> args, {
    EnhancementService? service,
    Future<Directory> Function()? root,
  }) async {
    try {
      final enh = service ?? EnhancementService.instance;
      switch (method) {
        case 'inGameEnhancementsLoad':
          final game = _inGameModel(args);
          final download = args['download'] as bool? ?? true;
          final view = await enh.open(game, 'switch', download: download);
          return _serializeEnhancementView(view);
        case 'inGameEnhancementsToggle':
          final game = _inGameModel(args);
          final itemId = args['itemId']?.toString() ?? '';
          final enabled = args['enabled'] == true;
          if (itemId.isEmpty) return {'ok': false, 'error': 'Missing itemId'};
          final view = await enh.open(game, 'switch', download: true);
          EnhancementItem? target;
          for (final item in view.items) {
            if (item.id == itemId) {
              target = item;
              break;
            }
          }
          if (target == null) return {'ok': false, 'error': 'Entry not found'};
          final next = await enh.setActive(game, 'switch', view, target, enabled);
          return _serializeEnhancementView(next);
        case 'inGameEnhancementsRestore':
          final game = _inGameModel(args);
          final view = await enh.open(game, 'switch', download: false);
          await enh.restore(view.identity.storeKey);
          final next = await enh.open(game, 'switch', download: false);
          return _serializeEnhancementView(next);
        case 'inGameModsList':
          final titleId = args['titleId']?.toString() ?? '';
          if (titleId.isEmpty) return {'ok': false, 'error': 'Missing titleId'};
          final mods = await MelonxModsService.list(await (root ?? rootDirectory)(), titleId);
          return {'ok': true, 'mods': _serializeMods(mods)};
        case 'inGameModsToggle':
          final titleId = args['titleId']?.toString() ?? '';
          final name = args['name']?.toString() ?? '';
          final enabled = args['enabled'] == true;
          if (titleId.isEmpty || name.isEmpty) return {'ok': false, 'error': 'Missing mod parameters'};
          final directory = await (root ?? rootDirectory)();
          await MelonxModsService.setEnabled(directory, titleId, name, enabled);
          final mods = await MelonxModsService.list(directory, titleId);
          return {'ok': true, 'mods': _serializeMods(mods)};
        default:
          return {'ok': false, 'error': 'Unknown method: $method'};
      }
    } on Object catch (error) {
      return {'ok': false, 'error': error.toString()};
    }
  }

  static GameModel _inGameModel(Map<String, dynamic> args) {
    final gamePath = args['gamePath']?.toString() ?? '';
    final rawName = args['gameName']?.toString().trim() ?? '';
    final titleId = args['titleId']?.toString().trim();
    final romname = gamePath.isNotEmpty ? path.basename(gamePath) : (rawName.isNotEmpty ? rawName : 'switch');
    final display = rawName.isNotEmpty ? rawName : path.basenameWithoutExtension(romname);
    return GameModel(
      romname: romname,
      realname: display,
      name: display,
      year: '',
      developer: '',
      publisher: '',
      genre: '',
      players: '',
      rating: 0,
      romPath: gamePath.isNotEmpty ? gamePath : null,
      titleId: (titleId != null && titleId.isNotEmpty) ? titleId : null,
    );
  }

  static List<Map<String, dynamic>> _serializeMods(List<MelonxMod> mods) => [
    for (final mod in mods)
      {
        'name': mod.name,
        'enabled': mod.enabled,
        'romfs': mod.romfs,
        'exefs': mod.exefs,
        'cheats': mod.cheats,
      },
  ];

  static Map<String, dynamic> _serializeEnhancementView(EnhancementGameView view) => {
    'ok': true,
    'known': view.identity.known,
    'downloaded': view.downloaded,
    'installed': view.installed,
    'titleId': view.identity.key,
    'version': view.identity.version,
    'problem': view.identity.problem.name,
    'activeCount': view.activeCount,
    'catalogueRevision': view.catalogueRevision,
    'credits': view.credits,
    'buildUnknown': MelonxEnhancementAdapter.buildUnknown(view.items),
    'engineRefreshHz': MelonxEnhancementAdapter.engineRefresh(view.items),
    'items': [
      for (final item in view.items)
        {
          'id': item.id,
          'name': item.name,
          'category': item.category.name,
          'status': item.status.name,
          'canActivate': item.canActivate,
          'problem': item.problem.name,
          'author': item.author,
          'description': item.description,
          'compatibility': item.compatibility,
          'exclusiveGroup': item.exclusiveGroup,
          'flags': EnhancementFlags.ofItem(item),
          'refreshHz': item.payload['refreshHz'],
        },
    ],
  };

  static Future<Map<String, dynamic>> _storedGraphics(
    String gamePath, {
    String? verifiedTitleId,
    bool loadedOnly = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final key = _graphicsKey(gamePath);
    var text = prefs.getString(key);
    if (text == null) {
      File? file;
      try {
        file = await durableGraphicsFile();
      } on Object {
        file = null;
      }
      final kept = (await _durableGraphics(file))[key];
      if (kept is String) {
        text = kept;
        await prefs.setString(key, kept);
      }
    } else {
      await _keepDurableGraphics(key, text);
    }
    final decoded = text == null ? null : jsonDecode(text);
    final saved = decoded is Map ? Map<String, dynamic>.from(decoded) : <String, dynamic>{};
    // Older preferences contain only resolution/filter. Fill missing options from
    // the imported personal profile before applying explicit per-game overrides.
    {
      if (!Platform.isIOS) return saved;
      final root = await rootDirectory();
      final global = File(path.join(root.path, 'config.json'));
      final configurations = Directory(path.join(root.path, 'config'));
      if (!await global.exists() && !await configurations.exists()) return saved;
      final values = <String, dynamic>{};
      if (await global.exists() && await global.length() <= 4 * 1024 * 1024) {
        values.addAll(
          Map<String, dynamic>.from(jsonDecode(await global.readAsString())),
        );
      }
      if (await configurations.exists()) {
        // Discovery already validated this title's metadata. Do not reopen
        // its old file or start the runtime just to preserve its settings.
        var title = verifiedTitleId;
        if (title == null && !loadedOnly) {
          final info = await content('metadata', filePath: gamePath);
          title = info['titleId']?.toString();
        }
        if (title != null && RegExp(r'^[a-fA-F0-9]{16}$').hasMatch(title)) {
          final file = File(
            path.join(configurations.path, '${title}_config.json'),
          );
          if (await file.exists() && await file.length() <= 4 * 1024 * 1024) {
            values.addAll(
              Map<String, dynamic>.from(jsonDecode(await file.readAsString())),
            );
          }
        }
      }
      final cleaned = await clearImportedThreading(
        await SharedPreferences.getInstance(),
        _graphicsKey(gamePath),
        values,
        saved,
      );
      return {...migratedGraphics(values), ...cleaned};
    }
  }

  static const _threadingCheckedKey = 'rewindbox.melonx.threadingImportChecked553';

  /// Builds 549 to 551 imported the standalone config's stored threading Off
  /// (1) as `backendThreading: false`, and any later per-game save kept it as
  /// if the player had chosen it. Once per game, a stored false next to that
  /// imported Off is cleared, so the engine default (On, as in the standalone
  /// app) applies; a choice made afterwards is kept.
  static Future<Map<String, dynamic>> clearImportedThreading(
    SharedPreferences prefs,
    String key,
    Map<String, dynamic> imported,
    Map<String, dynamic> saved,
  ) async {
    final checked = prefs.getStringList(_threadingCheckedKey) ?? const <String>[];
    if (checked.contains(key)) return saved;
    var result = saved;
    if (imported['backendThreading'] == 1 && saved['backendThreading'] == false) {
      result = Map<String, dynamic>.from(saved)..remove('backendThreading');
      if (!await prefs.setString(key, jsonEncode(result))) return saved;
    }
    await prefs.setStringList(_threadingCheckedKey, [...checked, key]);
    return result;
  }

  static Map<String, dynamic> migratedGraphics(Map<String, dynamic> source) {
    final result = <String, dynamic>{};
    final scale = source['resScale'];
    if (scale is num && scale.isFinite && scale >= 0.5 && scale <= 2)
      result['resolution'] = scale.toDouble();
    if (source['disableShaderCache'] is bool)
      result['shaderCache'] = !(source['disableShaderCache'] as bool);
    if (source['enableAsyncShaderCompilation'] is bool)
      result['asyncShaders'] = source['enableAsyncShaderCompilation'];
    if (source['vSyncMode'] is int &&
        const {0, 1}.contains(source['vSyncMode']))
      result['vsync'] = source['vSyncMode'] == 0;
    else if (source['disableVSync'] is bool)
      result['vsync'] = !(source['disableVSync'] as bool);
    // backendThreading is not imported: standalone MeloNX stores Off by
    // default but forces On at every launch (RyujinxController), so its
    // saved value never reached the engine there either.
    if (source['donateGuestMemory'] is bool) result['donateMemory'] = source['donateGuestMemory'];
    final aspect = source['aspectRatio'];
    if (aspect is int && aspect >= 0 && aspect <= 5) result['aspectRatio'] = aspect;
    if (source['enableHostMemoryBudgetTracking'] is bool)
      result['hostMemoryBudget'] = source['enableHostMemoryBudgetTracking'];
    if (source['enableTextureRecompression'] is bool)
      result['textureRecompression'] = source['enableTextureRecompression'];
    final filter = source['scalingFilter'];
    if (filter is int && filter >= 0 && filter < 4)
      result['filter'] = ['bilinear', 'nearest', 'fsr', 'area'][filter];
    return result;
  }

  static Future<void> saveGraphics(
    String gamePath,
    Map<String, dynamic> settings,
  ) async {
    final key = _graphicsKey(gamePath);
    // The engine refresh of an FPS code belongs to the launch, not to the
    // player's choice (the in-game menu saves the session's settings back).
    final text = jsonEncode(Map<String, dynamic>.from(settings)..remove(MelonxEnhancementAdapter.refreshKey));
    if (!await (await SharedPreferences.getInstance()).setString(key, text)) {
      throw StateError('Graphics configuration could not be saved');
    }
    await _keepDurableGraphics(key, text);
  }

  /// A library row written before an update can still name the previous
  /// container (`/var/mobile/Containers/Data/Application/<old>/Documents/...`)
  /// until the next scan; the same file now lives under this container's
  /// Documents (build 586, 28 October 2026: the first Hogwarts Legacy launch
  /// after the update failed with localGameRequired, the next one worked).
  static Future<String> inCurrentDocuments(String gamePath) async {
    final marker = gamePath.indexOf('/Documents/');
    if (marker < 0 || await File(gamePath).exists()) return gamePath;
    final documents = await getApplicationDocumentsDirectory();
    final moved = path.join(documents.path, gamePath.substring(marker + '/Documents/'.length));
    return moved != gamePath && await File(moved).exists() ? moved : gamePath;
  }

  /// Whether this build embeds the Switch framework. A loaded Switch 2
  /// runtime can block launching Switch games while their library stays visible.
  /// Use the read-only probe: 'diagnostics' loads the engine (IPA 728).
  static Future<bool> runtimeAvailable() async {
    _installDiagnostics();
    try {
      final report = await channel.invokeMethod<Object?>('availability');
      return report is Map && (report['framework'] ?? report['available']) == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static bool isRetiredLink(String value) {
    final scheme = Uri.tryParse(value)?.scheme.toLowerCase();
    return scheme == 'melonx' || scheme == 'atariemulator';
  }

  static Future<Map<String, dynamic>?> verifyMemoryAccess() async {
    try {
      final access = await channel.invokeMapMethod<String, dynamic>(
        'memoryEntitlements',
      );
      if (access?['checked'] != true ||
          [
            'allowed',
            'increasedMemoryLimit',
            'extendedRequired',
            'extendedVirtualAddressing',
          ].any((key) => access?[key] is! bool)) {
        return {'success': false, 'error': 'entitlementCheckFailed'};
      }
      if (access?['allowed'] == true &&
          access?['increasedMemoryLimit'] == true &&
          (access?['extendedRequired'] == false ||
              access?['extendedVirtualAddressing'] == true))
        return null;
      return {
        'success': false,
        'error': 'memoryEntitlements',
        'diagnostic': [
          if (access?['increasedMemoryLimit'] != true)
            'com.apple.developer.kernel.increased-memory-limit',
          if (access?['extendedRequired'] == true &&
              access?['extendedVirtualAddressing'] != true)
            'com.apple.developer.kernel.extended-virtual-addressing',
        ].join('\n'),
      };
    } catch (error) {
      return {
        'success': false,
        'error': 'entitlementCheckFailed',
        'stage': 'entitlements',
        'diagnostic': error.toString(),
      };
    }
  }

  /// RewindBox catalogue cheats the player did not choose in RewindBox are
  /// disabled before the game starts. Never blocks a launch.
  static Future<void> _disableUnlistedCatalogueCheats() async {
    try {
      final chosen = MelonxEnhancementAdapter.chosenKeys(await EnhancementService.instance.store.all());
      final titles = await MelonxEnhancementAdapter.disableUnchosenCatalogueCheats(await rootDirectory(), chosen);
      if (titles.isNotEmpty) {
        MelonxLaunchDiagnostics.record('cheats', 'unchosenDisabled', {'titles': titles.join(',')});
      }
    } catch (error) {
      MelonxLaunchDiagnostics.record('cheats', 'unlistedCheckFailed', {'error': error.runtimeType.toString()});
    }
  }

  static Future<Map<String, dynamic>> launch({
    required String gamePath,
    required String locale,
    BuildContext? context,
  }) async {
    _installDiagnostics();
    final attempt = DateTime.now().toUtc().microsecondsSinceEpoch.toString();
    MelonxLaunchDiagnostics.record('selection', 'begin', {
      'attempt': attempt,
      'gamePath': gamePath,
    });
    final result = await _launch(
      gamePath: gamePath,
      locale: locale,
      context: context,
    );
    // This service's own refusal (restrictedHere) restates a known restriction;
    // only a native answer classifies a new one.
    if (result['requiresRestart'] == true && result['restrictedHere'] != true) {
      if (result['sessionActive'] == true) {
        engineQuarantined = true;
      } else if (result['error'] == 'jitRestartRequired') {
        jitRestartRequired = true;
      } else {
        donorRetained = true;
      }
    }
    MelonxLaunchDiagnostics.record(
      result['stage']?.toString() ?? 'launchResult',
      result['success'] == true ? 'passed' : 'failed',
      {...result, 'attempt': attempt},
    );
    return result;
  }

  static Future<Map<String, dynamic>> _launch({
    required String gamePath,
    required String locale,
    BuildContext? context,
  }) async {
    if (_launching || _editing) return {'success': false, 'error': 'busy'};
    // A donor the last session kept is retired again first: only a native proof
    // that it is released lets this session start.
    if (nativeQuarantined) await refreshSessionQuarantine();
    if (nativeQuarantined)
      return {
        'success': false,
        'error': 'quarantined',
        'stage': 'close',
        'sessionActive': engineQuarantined,
        'requiresRestart': true,
        'restrictedHere': true,
      };
    _launching = true;
    var nativeTransaction = false;
    var launched = false;
    try {
      if (!Platform.isIOS || isRetiredLink(gamePath)) {
        return {'success': false, 'error': 'localGameRequired'};
      }
      gamePath = await inCurrentDocuments(gamePath);
      MelonxLaunchDiagnostics.record('file', 'begin');
      if (!gameExtensions.contains(
            path.extension(gamePath).replaceFirst('.', '').toLowerCase(),
          ) ||
          !await File(gamePath).exists()) {
        return {'success': false, 'error': 'localGameRequired'};
      }
      final bytes = await File(gamePath).length();
      if (bytes == 0)
        return {
          'success': false,
          'error': 'invalidContent',
          'stage': 'file',
          'diagnostic': 'The local game file is empty.',
        };
      MelonxLaunchDiagnostics.record('file', 'passed', {'bytes': bytes});
      await _disableUnlistedCatalogueCheats();
      MelonxLaunchDiagnostics.record('entitlements', 'begin');
      final accessFailure = await verifyMemoryAccess();
      if (accessFailure != null) return accessFailure;
      MelonxLaunchDiagnostics.record('entitlements', 'passed');
      MelonxLaunchDiagnostics.record('runtime', 'begin');
      final report = await channel.invokeMapMethod<String, dynamic>(
        'diagnostics',
      );
      if (report?['available'] != true) {
        final switch2Loaded = report?['framework'] == true &&
            report?['recoveryRequired'] != true &&
            report?['switch2EngineLoaded'] == true;
        return {
          'success': false,
          'error': switch2Loaded ? 'switch2EngineLoaded' : 'runtimeUnavailable',
          'diagnostic': report?['diagnostic'],
          'stage': 'runtime',
        };
      }
      MelonxLaunchDiagnostics.record('runtime', 'passed');
      // The native launch worker owns the complete content preflight. Running
      // it here as well reloaded keys and inspected the same game/firmware twice.
      // Configure the synchronous journal before entering any launch/JIT work;
      // Flutter's asynchronous event relay cannot survive a native termination.
      try {
        await channel.invokeMethod<Object?>('configureLaunchJournal', {
          'path': await ConfigService.getLogFilePath(),
        });
      } catch (_) {
        // Diagnostic I/O must never prevent an otherwise valid game launch.
      }
      // The integrated helper is the only JIT method. The removed StikDebug
      // fallback ran the pre-iOS 26 RX/RW probe, which iOS 26 kills.
      MelonxLaunchDiagnostics.record('jitHelper', 'begin', {
        'diagnostic': 'Embedded helper with LocalDevVPN route.',
      });
      if (report?['jitArenaReady'] == true) {
        final state = await _jit.invokeMapMethod<String, dynamic>('status');
        if (state?['debugged'] != true)
          return {
            'success': false,
            'error': 'jitUnavailable',
            'stage': 'jitHelper',
            'diagnostic':
                'The RewindBox process no longer has JIT authorization.',
          };
      }
      if (report?['jitArenaReady'] != true) {
        if (!await PairingFileService.hasStoredPairingFile()) {
          final title = context != null && context.mounted
              ? PairingFileLocale.get(context, PairingFileLocale.pickerTitle)
              : null;
          final imported = await PairingFileService.importFromPicker(
            dialogTitle: title,
          );
          if (imported == null)
            return {'success': false, 'error': 'jitPairingCancelled'};
        }
        // Read-only route proof. Neither this service nor the native helper
        // creates a VPN or changes the user's selected JIT method.
        await StikjitBridge.probeLocalDevVpnRoute();
        nativeTransaction = true;
        final jit = await _jit.invokeMapMethod<String, dynamic>('prepareJit', {
          'pairingFilePath': (await PairingFileService.storedFile()).path,
        });
        if (jit?['success'] != true ||
            jit?['helperConnected'] != true ||
            jit?['pidAttached'] != true ||
            jit?['debugged'] != true) {
          return {
            'success': false,
            'error': 'jitUnavailable',
            'diagnostic': jit?['message'],
            'stage': 'jitHelper',
          };
        }
      }
      final response = await channel.invokeMethod<Object?>('launch', {
        'gamePath': gamePath,
        'locale': locale,
        'jitBackend': 'builtin',
        'graphics': await graphicsForGame(gamePath, forLaunch: true),
      });
      final result = response is Map
          ? Map<String, dynamic>.from(response)
          : {'success': false, 'error': 'invalidResponse'};
      if (result['success'] == true &&
          (result['firstMetalFramePresented'] != true ||
              result['jitMappingConfirmed'] != true)) {
        return {
          'success': false,
          'error': 'invalidNativeStart',
          'stage': 'firstFrame',
          'diagnostic':
              'Native success omitted the required first-frame or JIT evidence.',
        };
      }
      launched = result['success'] == true;
      return result;
    } on MissingPluginException {
      return {'success': false, 'error': 'runtimeUnavailable'};
    } on PlatformException catch (error) {
      return {
        'success': false,
        'error': error.code == 'localdevvpn_route_unavailable'
            ? 'jitUnavailable'
            : error.code,
        'diagnostic': error.message,
        'nativeStatus': error.code,
        'stage': 'methodChannel',
      };
    } catch (error) {
      return {
        'success': false,
        'error': 'launchFailed',
        'diagnostic': error.toString(),
      };
    } finally {
      if (nativeTransaction && !launched) {
        try {
          await channel.invokeMethod<Object?>('cancelJit');
        } catch (_) {}
      }
      _launching = false;
    }
  }
}

class MelonxContentException extends StateError {
  MelonxContentException(this.code, super.message, {this.nativeType});
  final String? nativeType;
  final String code;
}
