import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../dolphin_internal_v2_service.dart';
import '../dolphin_system_files.dart';
import '../storage/storage_picker_copies.dart';
import 'wiimmfi_store.dart';

export 'wiimmfi_store.dart' show WiimmfiException;

abstract final class WiimmfiService {
  static final importPhase = ValueNotifier<String>('idle');
  static bool _cancelRequested = false;
  static const _channel = MethodChannel('neostation/dolphin_internal');
  static Future<WiimmfiStore> _store() async => WiimmfiStore(
    Directory(
      p.join(
        (await DolphinInternalV2Service.rootDirectory()).path,
        'Metadata',
        'Wiimmfi',
      ),
    ),
  );

  static Future<Map<String, dynamic>> settings() async =>
      (await _store()).load();

  static Future<Map<String, dynamic>> status({
    bool includeNetworkPath = false,
  }) async {
    try {
      final root = await DolphinInternalV2Service.rootDirectory();
      return await _channel.invokeMapMethod<String, dynamic>('wiimmfiStatus', {
            'nandDirectory': p.join(root.path, 'User', 'Wii'),
            if (includeNetworkPath) 'includeNetworkPath': true,
          }) ??
          {'supported': false, 'nandRecognized': false};
    } on MissingPluginException {
      return {'supported': false, 'nandRecognized': false};
    }
  }

  // Wii images live in the app container, whose path iOS can change when the
  // app is updated or reinstalled (see IosLibraryRootRelocation). The part
  // below the private Dolphin library identifies the same declared image.
  static const _libraryMarker = '/NeoStation/Dolphin/Library/wii/';

  static String? _libraryRelative(String path) {
    final normalized = p.posix.normalize(path.replaceAll(r'\', '/'));
    final index = normalized.lastIndexOf(_libraryMarker);
    if (index < 0) return null;
    final relative = normalized.substring(index + _libraryMarker.length);
    return relative.isEmpty ? null : relative;
  }

  /// The declaration of [gamePath]: its exact key, or the same library file
  /// declared before iOS moved the app container. The fingerprint and native
  /// identity are still verified before any online launch.
  static Map<String, dynamic>? declarationFor(
    Map<String, dynamic>? settings,
    String gamePath,
  ) {
    final images = settings?['images'];
    if (images is! Map) return null;
    final key = p.normalize(p.absolute(gamePath));
    final exact = images[key];
    if (exact is Map) return Map<String, dynamic>.from(exact);
    final relative = _libraryRelative(key);
    if (relative == null) return null;
    Map<String, dynamic>? newest;
    for (final entry in images.entries) {
      final value = entry.value;
      if (value is! Map || _libraryRelative('${entry.key}') != relative) {
        continue;
      }
      if (newest == null ||
          '${value['registeredAt']}'.compareTo('${newest['registeredAt']}') >
              0) {
        newest = Map<String, dynamic>.from(value);
      }
    }
    return newest;
  }

  /// Mode of the most recent Dolphin Wii launch in this app session, for the
  /// diagnostic: 'online', or the reason it stayed offline ('offline' when
  /// the services are off, 'offlineNotDeclared', 'offlineUndeclaredCopy',
  /// 'offlineChosen').
  static String? lastLaunchMode;

  /// Number of registered prepared images. Zero while services are enabled
  /// means every Wii game still starts offline.
  static int registeredGames(Map<String, dynamic>? settings) {
    final images = settings?['images'];
    return images is Map ? images.values.whereType<Map>().length : 0;
  }

  static Future<void> setEnabled(bool value) =>
      DolphinInternalV2Service.withSystemMutation(() async {
        if (value) {
          final readiness = await status();
          if (readiness['supported'] != true) {
            throw const WiimmfiException('engineUnavailable');
          }
          if (readiness['tlsFilesValid'] == false) {
            throw const WiimmfiException('tlsFilesRejected');
          }
        }
        final store = await _store();
        await store.save({...await store.load(), 'enabled': value});
      });

  static Future<void> clear() =>
      DolphinInternalV2Service.withSystemMutation(() async {
        await (await _store()).clear();
      });

  static Future<void> cancelImport() async {
    if (importPhase.value == 'committing' || importPhase.value == 'idle') {
      return;
    }
    _cancelRequested = true;
    await _channel.invokeMethod<void>('wiimmfiCancelImport');
  }

  static Future<Map<String, dynamic>?> importProgress() async {
    if (importPhase.value != 'native') {
      return {'phase': 'importNand', 'percent': null};
    }
    return _channel.invokeMapMethod<String, dynamic>('wiimmfiImportProgress');
  }

  /// Imports the player's own BootMii NAND. Afterwards online services are
  /// enabled and every compatible Wii game of the library is prepared: the
  /// console is the only thing the player provides.
  static Future<bool> importBootMii() async {
    final imported = await _importBootMii();
    if (imported) {
      try {
        await setEnabled(true);
        await autoPrepareLibrary();
      } catch (_) {
        // The panel shows what is still missing; the import itself succeeded.
      }
    }
    return imported;
  }

  static Future<bool>
  _importBootMii() => DolphinInternalV2Service.withSystemMutation(() async {
    _cancelRequested = false;
    importPhase.value = 'selecting';
    try {
      if ((await status())['supported'] != true) {
        throw const WiimmfiException('engineUnavailable');
      }
      final selection = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['bin'],
        allowMultiple: true,
        withData: false,
      );
      if (selection == null) return false;
      if (_cancelRequested) throw const WiimmfiException('cancelled');
      File? nand;
      File? keys;
      final copies = <File, int>{};
      try {
        for (final pick in selection.files) {
          if (pick.path == null) throw const WiimmfiException('invalidNand');
          final file = File(pick.path!);
          final size = await file.length();
          copies[file] = size;
          if ((size == 0x21000000 || size == 0x21000400) && nand == null) {
            nand = file;
          } else if (size == 0x400 && keys == null) {
            keys = file;
          } else {
            throw const WiimmfiException('invalidNand');
          }
        }
        if (nand == null ||
            (await nand.length() == 0x21000000 && keys == null)) {
          throw const WiimmfiException('keysRequired');
        }
        final root = await DolphinInternalV2Service.rootDirectory();
        final current = Directory(p.join(root.path, 'User', 'Wii'));
        // Old generic imports may still lack protection and backup exclusion.
        // Apply them before any current/previous snapshot can be renamed.
        if (await current.parent.exists()) {
          await for (final snapshot in current.parent.list(
            followLinks: false,
          )) {
            final name = p.basename(snapshot.path);
            if (name != 'Wii' &&
                !RegExp(r'^Wii\.previous(?:-\d+)?$').hasMatch(name)) {
              continue;
            }
            if (_cancelRequested) throw const WiimmfiException('cancelled');
            await _channel.invokeMethod<void>('wiimmfiProtectNand', {
              'directory': snapshot.path,
            });
          }
        }
        await DolphinSystemFiles.replaceSnapshot(current, (stage) async {
          if (_cancelRequested) throw const WiimmfiException('cancelled');
          importPhase.value = 'native';
          final outcome = await _channel.invokeMethod<int>('wiimmfiImport', {
            'imagePath': nand!.path,
            'keysPath': keys?.path,
            'stageDirectory': stage.path,
          });
          if (outcome != 0) {
            throw WiimmfiException(switch (outcome) {
              1 => 'cancelled',
              4 => 'tlsFilesRejected',
              _ => 'invalidNand',
            });
          }
          if (_cancelRequested) throw const WiimmfiException('cancelled');
          importPhase.value = 'preserving';
          await preserveWiiSaveData(current, stage);
          // Preserve console credentials privately; no contents enter logs or config.
          await _channel.invokeMethod<void>('wiimmfiProtectNand', {
            'directory': stage.path,
          });
          if (_cancelRequested) throw const WiimmfiException('cancelled');
          importPhase.value = 'committing';
          return 1;
        });
        return true;
      } finally {
        for (final entry in copies.entries) {
          await StoragePickerCopies.discardAfterVerifiedImport(
            entry.key.path,
            expectedLength: entry.value,
          );
        }
      }
    } finally {
      importPhase.value = 'idle';
    }
  });

  static Future<Map<String, dynamic>> identity(String gamePath) async {
    final value = await _channel.invokeMapMethod<String, dynamic>(
      'saveIdentity',
      {'gamePath': gamePath, 'system': 'wii'},
    );
    if (value == null ||
        value['system'] != 'wii' ||
        value['revision'] is! int ||
        !RegExp(r'^[A-Z0-9]{6}$').hasMatch('${value['gameId']}')) {
      throw const WiimmfiException('gameUnknown');
    }
    return value;
  }

  /// Receipt of an original Mario Kart Wii registered for RewindBox's own
  /// Wiimmfi patch (Core ABI 8). Each online launch boots main.dol and
  /// StaticR.rel patched in memory; the image itself is never modified.
  static const rewindboxPatch = 'rewindboxOnTheFly';
  static const rewindboxPatchRevision = 1;

  static bool preparedByRewindBox(Map<String, dynamic>? receipt) =>
      receipt?['patchVerification'] == rewindboxPatch;

  /// What RewindBox's built-in patcher can do with this image: 'original'
  /// (original Mario Kart Wii, PAL/USA/Japan/Korea, that it can patch),
  /// 'wiimmfi' (already patched for Wiimmfi, e.g. by the official patcher),
  /// 'unsupported' (another game), 'modified' (Mario Kart Wii whose files are
  /// not the original ones) or 'unknown' (unreadable, or an older Core).
  /// The Core only reads the image.
  static Future<String> patchProbe(String gamePath) async {
    final key = p.normalize(p.absolute(gamePath));
    FileStat? before;
    try {
      before = await File(gamePath).stat();
    } on FileSystemException {
      // The Core reports the unreadable image.
    }
    final known = _probes[key];
    if (before != null &&
        known != null &&
        known.size == before.size &&
        known.modified == before.modified &&
        known.changed == before.changed) {
      return known.state;
    }
    String state;
    try {
      final value = await _channel.invokeMethod<int>('wiimmfiPatchProbe', {
        'gamePath': gamePath,
      });
      state = switch (value) {
        1 => 'original',
        2 => 'wiimmfi',
        0 => 'unsupported',
        -2 => 'modified',
        _ => 'unknown',
      };
    } on MissingPluginException {
      state = 'unknown';
    } on PlatformException {
      state = 'unknown';
    }
    if (before != null && state != 'unknown') {
      _probes[key] = (
        size: before.size,
        modified: before.modified,
        changed: before.changed,
        state: state,
      );
    }
    return state;
  }

  // Probe answers for files whose size and dates are unchanged, in this app
  // process only: the panel refreshes often and the Core reads ~8 MiB.
  static final _probes =
      <String, ({int size, DateTime modified, DateTime changed, String state})>{};

  /// An image RewindBox takes online by itself, registered automatically:
  /// [rewindboxPatch] for an original Mario Kart Wii, or an image already
  /// patched for Wiimmfi. Its files are checked again at every launch.
  static const detectedWiimmfi = 'detectedWiimmfi';

  static bool _automatic(Map<String, dynamic>? receipt) =>
      receipt?['patchVerification'] == rewindboxPatch ||
      receipt?['patchVerification'] == detectedWiimmfi;

  /// Registers [gamePath] when RewindBox can take it online by itself: an
  /// original Mario Kart Wii (patched in memory at each online launch) or an
  /// image already patched for Wiimmfi. Returns the registration kind, or null
  /// for a game that needs the official patcher. The image is only read.
  static Future<String?> autoPrepare(String gamePath) async {
    final verification = switch (await patchProbe(gamePath)) {
      'original' => rewindboxPatch,
      'wiimmfi' => detectedWiimmfi,
      _ => null,
    };
    if (verification == null) return null;
    await DolphinInternalV2Service.withSystemMutation(() async {
      final library = await DolphinInternalV2Service.libraryDirectory('wii');
      final file = File(gamePath);
      if (!p.isWithin(
        await library.resolveSymbolicLinks(),
        await file.resolveSymbolicLinks(),
      )) {
        throw const WiimmfiException('unsafePath');
      }
      final stat = await file.stat();
      final meta = await identity(gamePath);
      final store = await _store();
      final state = await store.load();
      final images = Map<String, dynamic>.from(state['images'] as Map);
      images[p.normalize(p.absolute(gamePath))] = {
        ...meta,
        'size': stat.size,
        'patchVerification': verification,
        if (verification == rewindboxPatch)
          'patchRevision': rewindboxPatchRevision,
        'registeredAt': DateTime.now().toUtc().toIso8601String(),
      };
      await store.save({...state, 'images': images});
    });
    return verification;
  }

  /// Prepares every unregistered game of the private Wii library, once the
  /// console is imported and online services are on. Returns how many games
  /// were registered; games RewindBox cannot patch stay offline.
  static Future<int> autoPrepareLibrary() async {
    final state = await settings();
    if (state['enabled'] != true) return 0;
    final readiness = await status();
    if (readiness['supported'] != true ||
        readiness['nandRecognized'] != true ||
        readiness['tlsFilesValid'] == false) {
      return 0;
    }
    final library = await DolphinInternalV2Service.libraryDirectory('wii');
    if (!await library.exists()) return 0;
    final extensions = DolphinInternalV2Service.extensionsFor('wii');
    var prepared = 0;
    await for (final entry in library.list(recursive: true, followLinks: false)) {
      if (entry is! File) continue;
      final extension = p.extension(entry.path).replaceFirst('.', '');
      if (!extensions.contains(extension.toLowerCase()) ||
          declarationFor(await settings(), entry.path) != null) {
        continue;
      }
      try {
        if (await autoPrepare(entry.path) != null) prepared++;
      } catch (_) {
        // An unreadable image stays as it is; the next launch tries again.
      }
    }
    return prepared;
  }

  /// Explicit user declaration, never a claim that the security patch was
  /// certified by RewindBox. Hash the exact image and bind its native metadata.
  static Future<void> registerPatchedImage(
    String gamePath, {
    void Function(double)? onProgress,
  }) => _registerImage(gamePath, 'userDeclaredOfficial', onProgress: onProgress);

  static Future<void> _registerImage(
    String gamePath,
    String verification, {
    void Function(double)? onProgress,
  }) => DolphinInternalV2Service.withSystemMutation(() async {
    final library = await DolphinInternalV2Service.libraryDirectory('wii');
    final file = File(gamePath);
    if (!p.isWithin(
      await library.resolveSymbolicLinks(),
      await file.resolveSymbolicLinks(),
    )) {
      throw const WiimmfiException('unsafePath');
    }
    final before = await file.stat();
    if (before.type != FileSystemEntityType.file || before.size <= 0) {
      throw const WiimmfiException('gameUnknown');
    }
    final meta = await identity(gamePath);
    var bytesRead = 0;
    var percent = 0;
    onProgress?.call(0);
    final digest =
        (await sha256
                .bind(
                  file.openRead().map((chunk) {
                    bytesRead += chunk.length;
                    final next = (bytesRead * 100 ~/ before.size).clamp(0, 100);
                    if (next != percent) {
                      percent = next;
                      onProgress?.call(percent / 100);
                    }
                    return chunk;
                  }),
                )
                .first)
            .toString();
    final after = await file.stat();
    if (bytesRead != before.size ||
        after.size != before.size ||
        after.modified != before.modified ||
        after.changed != before.changed) {
      throw const WiimmfiException('imageChanged');
    }
    final store = await _store();
    final state = await store.load();
    final images = Map<String, dynamic>.from(state['images'] as Map);
    images[p.normalize(p.absolute(gamePath))] = {
      ...meta,
      'sha256': digest,
      'size': bytesRead,
      'patchVerification': verification,
      if (verification == rewindboxPatch)
        'patchRevision': rewindboxPatchRevision,
      'registeredAt': DateTime.now().toUtc().toIso8601String(),
    };
    await store.save({...state, 'images': images});
    _rememberVerified(gamePath, after, digest);
  });

  // A complete fingerprint computed by this app process, with the file's size
  // and dates at that moment. While they are all unchanged, the launch check
  // does not read the whole image again; any write or replacement changes
  // them and the complete fingerprint is computed again. Never persisted.
  static final _verifiedImages =
      <String, ({int size, DateTime modified, DateTime changed, String sha256})>{};

  static void _rememberVerified(String gamePath, FileStat stat, String sha256) {
    _verifiedImages[p.normalize(p.absolute(gamePath))] = (
      size: stat.size,
      modified: stat.modified,
      changed: stat.changed,
      sha256: sha256,
    );
  }

  static Future<String> _fingerprint(String gamePath) async {
    final file = File(gamePath);
    final before = await file.stat();
    final known = _verifiedImages[p.normalize(p.absolute(gamePath))];
    if (known != null &&
        before.type == FileSystemEntityType.file &&
        known.size == before.size &&
        known.modified == before.modified &&
        known.changed == before.changed) {
      return known.sha256;
    }
    final digest = (await sha256.bind(file.openRead()).first).toString();
    final after = await file.stat();
    if (after.size == before.size &&
        after.modified == before.modified &&
        after.changed == before.changed) {
      _rememberVerified(gamePath, after, digest);
    }
    return digest;
  }

  static Future<bool> prepareLaunch(String gamePath, {bool? requested}) async =>
      (await launchPlan(gamePath, requested: requested)).online;

  /// How the last online launch was prepared, for the diagnostic:
  /// 'rewindbox' (RewindBox's patch applied in memory), 'detected' (an image
  /// already patched for Wiimmfi) or 'declared' (a copy the player declared).
  static String? lastLaunchPreparation;

  /// Whether this Wii launch goes online and, when it stays offline, why:
  /// 'servicesOff', 'notDeclared', 'undeclaredCopy' or 'offlineChosen'. The
  /// session shows that reason when the game then asks for the Wii network.
  /// [patch]: the Core boots the image with RewindBox's Wiimmfi patch.
  /// Nothing is asked: with the console imported and services on, a game
  /// RewindBox can take online is registered here and starts online.
  static Future<({bool online, String? notice, bool patch})> launchPlan(
    String gamePath, {
    bool? requested,
  }) async {
    lastLaunchPreparation = null;
    if (requested == false) {
      final readiness = await status();
      final abi = readiness['abi'];
      // Every Core from ABI 4 blocks the Wii network offline.
      if (readiness['supported'] != true && !(abi is int && abi >= 4)) {
        throw const WiimmfiException('engineUnavailable');
      }
      lastLaunchMode = 'offlineChosen';
      return (online: false, notice: 'offlineChosen', patch: false);
    }
    var state = await settings();
    if (state['enabled'] != true) {
      if (requested == true) throw const WiimmfiException('disabled');
      lastLaunchMode = 'offline';
      return (online: false, notice: 'servicesOff', patch: false);
    }
    final readiness = await status();
    final ready =
        readiness['supported'] == true &&
        readiness['nandRecognized'] == true &&
        readiness['tlsFilesValid'] != false;
    var receipt = declarationFor(state, gamePath);
    // RewindBox decides from the files themselves: an original Mario Kart
    // Wii is patched, an image already patched boots as it is. The Core checks
    // the original files again before it patches.
    String? automatic;
    if (ready && (receipt == null || _automatic(receipt))) {
      final probe = await patchProbe(gamePath);
      if (probe == 'original' || probe == 'wiimmfi') {
        if (receipt == null) {
          try {
            await autoPrepare(gamePath);
          } on WiimmfiException {
            // Not in the private library: the launch stays offline.
          }
          state = await settings();
          receipt = declarationFor(state, gamePath);
        }
        if (receipt != null) automatic = probe;
      } else if (receipt != null) {
        // The registered image was replaced by one RewindBox cannot patch.
        receipt = null;
      }
    }
    if (receipt == null) {
      if (requested == true) throw const WiimmfiException('patchRequired');
      // A normal launch keeps the ordinary offline route, but it must never
      // look like an online session that silently fails in Nintendo WFC: an
      // unregistered copy of a registered game says so at once, any other
      // unregistered game when it asks for the network.
      final undeclaredCopy = await _undeclaredCopyOfDeclaredGame(
        state,
        gamePath,
      );
      lastLaunchMode = undeclaredCopy
          ? 'offlineUndeclaredCopy'
          : 'offlineNotDeclared';
      return (
        online: false,
        notice: undeclaredCopy ? 'undeclaredCopy' : 'notDeclared',
        patch: false,
      );
    }
    if (readiness['supported'] != true) {
      throw const WiimmfiException('engineUnavailable');
    }
    if (readiness['nandRecognized'] != true) {
      throw const WiimmfiException('nandMissing');
    }
    if (readiness['tlsFilesValid'] == false) {
      throw const WiimmfiException('tlsFilesRejected');
    }
    final meta = await identity(gamePath);
    if (meta['gameId'] != receipt['gameId'] ||
        meta['revision'] != receipt['revision'] ||
        meta['region'] != receipt['region'] ||
        (automatic == null &&
            await _fingerprint(gamePath) != receipt['sha256'])) {
      throw const WiimmfiException('imageChanged');
    }
    final patch = automatic == 'original';
    lastLaunchMode = 'online';
    lastLaunchPreparation = patch
        ? 'rewindbox'
        : automatic != null
        ? 'detected'
        : 'declared';
    return (online: true, notice: null, patch: patch);
  }

  static Future<bool> _undeclaredCopyOfDeclaredGame(
    Map<String, dynamic> state,
    String gamePath,
  ) async {
    final images = state['images'];
    if (images is! Map || images.isEmpty) return false;
    try {
      final gameId = (await identity(gamePath))['gameId'];
      return images.values.any(
        (value) => value is Map && value['gameId'] == gameId,
      );
    } catch (_) {
      // An unreadable identity keeps the ordinary offline route.
      return false;
    }
  }

  static DateTime? _diagnosticDate;
  static Map<String, dynamic>? _diagnostic;
  static Future<Map<String, dynamic>>? _diagnosticInFlight;
  // The service probe, then the console, the iPhone's own Internet path and
  // the steps the Core observed in the game's last online launch.
  static Future<Map<String, dynamic>> _withStatus(
    Map<String, dynamic>? network,
  ) async {
    int? games;
    try {
      games = registeredGames(await settings());
    } on WiimmfiException {
      // An unreadable configuration is reported by the panel itself.
    }
    return {
      ...?network,
      ...await status(includeNetworkPath: true),
      'lastLaunch': ?lastLaunchMode,
      'lastPreparation': ?lastLaunchPreparation,
      'registeredGames': ?games,
    };
  }

  static Future<Map<String, dynamic>> diagnosticSnapshot() =>
      _withStatus(_diagnostic);
  static Future<Map<String, dynamic>> diagnose({bool refresh = false}) async {
    if ((await settings())['enabled'] != true) {
      throw const WiimmfiException('disabled');
    }
    final age = _diagnosticDate == null
        ? null
        : DateTime.now().difference(_diagnosticDate!);
    if (!refresh &&
        age != null &&
        !age.isNegative &&
        age < const Duration(minutes: 5)) {
      return _withStatus(_diagnostic);
    }
    final network = await (_diagnosticInFlight ??= _probe().whenComplete(
      () => _diagnosticInFlight = null,
    ));
    return _withStatus(network);
  }

  static Future<Map<String, dynamic>> _probe() async {
    final result = <String, dynamic>{
      'dns': 'unknown',
      'website': 'unknown',
      'websiteTls': 'unknown',
      'authentication': 'notTested',
      'matchmaking': 'notTested',
      'players': null,
      'servers': 'unknown',
    };
    try {
      final addresses = await InternetAddress.lookup(
        'wiimmfi.de',
      ).timeout(const Duration(seconds: 8));
      result['dns'] = addresses.isEmpty ? 'failed' : 'resolved';
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8);
      try {
        final request = await client
            .headUrl(Uri.https('wiimmfi.de', '/'))
            .timeout(const Duration(seconds: 8));
        request.followRedirects = false;
        final response = await request.close().timeout(
          const Duration(seconds: 8),
        );
        result['websiteTls'] = 'reachable';
        result['website'] =
            response.statusCode >= 200 && response.statusCode < 400
            ? 'reachable'
            : 'unknown';
        result['httpStatus'] = response.statusCode;
      } on HandshakeException {
        result['websiteTls'] = 'failed';
      } on TimeoutException {
        result['website'] = 'timeout';
      } on SocketException {
        result['website'] = 'failed';
      } finally {
        client.close(force: true);
      }
    } on TimeoutException {
      result['dns'] = 'timeout';
    } catch (_) {
      if (result['dns'] == 'unknown') result['dns'] = 'failed';
      /* No raw URLs, addresses, console identities or network errors logged. */
    }
    _diagnosticDate = DateTime.now().toUtc();
    result['checkedAt'] = _diagnosticDate!.toIso8601String();
    return _diagnostic = result;
  }

  /// Ordered steps of the game's own traffic, as observed by the Core (ABI 6).
  static const gameStepKeys = [
    'networkSettings',
    'dns',
    'authentication',
    'profile',
    'matchmaking',
    'players',
  ];
  static const _stepStates = ['notObserved', 'waiting', 'replyReceived', 'failed'];

  /// Step states of the last online launch, or null before any such launch
  /// in this app session. A reply is never a login or matchmaking success.
  static Map<String, String>? gameSteps(Object? network) {
    final steps = network is Map ? network['steps'] : null;
    if (steps is! List) return null;
    return {
      for (final (index, key) in gameStepKeys.indexed)
        key: switch (index < steps.length ? steps[index] : null) {
          final int state when state >= 0 && state < _stepStates.length =>
            _stepStates[state],
          _ => 'notObserved',
        },
    };
  }

  /// Which service names the game itself looked up: 'originalNintendo' means
  /// the image still contacts the retired Nintendo/GameSpy service.
  static String imageDomain(Object? network) {
    if (network is! Map) return 'notObserved';
    final original = network['originalDomainLookups'];
    if (original is int && original > 0) return 'originalNintendo';
    final wiimmfi = network['wiimmfiLookups'];
    final failures = network['wiimmfiLookupFailures'];
    return (wiimmfi is int && wiimmfi > 0) || (failures is int && failures > 0)
        ? 'wiimmfi'
        : 'notObserved';
  }

  /// Explicitly select public or coarse fields. Never export Core log text,
  /// paths, addresses, host names, keys, certificates or data provided by a
  /// remote peer. Three distinct parts: the iPhone's Internet path, the
  /// service website, and the steps observed in the game.
  static Map<String, Object?> diagnosticReport(
    Map<String, dynamic> result, {
    String? enteredCode,
  }) {
    final game = result['lastGame'];
    final net = result['gameNetwork'];
    final path = result['networkPath'];
    final steps = gameSteps(net);
    return {
      'schema': 2,
      if (result['abi'] is int) 'wiimmfiAbi': result['abi'],
      if (result['coreRevision'] is String &&
          RegExp(r'^[a-f0-9]{7,40}$').hasMatch('${result['coreRevision']}'))
        'coreRevision': result['coreRevision'],
      'nandRecognized': result['nandRecognized'] == true,
      if (result['tlsFilesValid'] is bool)
        'tlsFilesValid': result['tlsFilesValid'],
      if (result['bootNand'] is int) 'bootNand': result['bootNand'],
      if (const {
        'online',
        'offline',
        'offlineNotDeclared',
        'offlineUndeclaredCopy',
        'offlineChosen',
      }.contains(result['lastLaunch']))
        'lastLaunch': result['lastLaunch'],
      if (result['registeredGames'] is int)
        'registeredGames': result['registeredGames'],
      if (const {
        'rewindbox',
        'detected',
        'declared',
      }.contains(result['lastPreparation']))
        'lastPreparation': result['lastPreparation'],
      // RewindBox's patch at the last launch (Core ABI 8): applied, or the
      // online boot was refused because the image did not match.
      if (result['patchState'] case final int state)
        'rewindboxPatch': state == 3
            ? 'applied'
            : state < 0
            ? 'refused'
            : 'notRequested',
      // The game asked for the Wii network while the session was offline:
      // the usual meaning of error 50130 in RewindBox.
      if (result['offlineNetworkRefusals'] is int)
        'offlineNetworkRefusals': result['offlineNetworkRefusals'],
      if (path is Map)
        'internet': {
          'path': const {'satisfied', 'unsatisfied'}.contains(path['status'])
              ? path['status']
              : 'unknown',
          for (final key in ['ipv4', 'wifi', 'cellular'])
            if (path[key] is bool) key: path[key],
        },
      'service': {
        if (result['httpStatus'] is int)
          'websiteHttpStatus': result['httpStatus'],
        for (final key in ['dns', 'websiteTls', 'website'])
          if (const {
            'resolved',
            'reachable',
            'failed',
            'timeout',
            'unknown',
          }.contains(result[key]))
            key: result[key],
      },
      // Kept for schema 1 readers; now observed instead of a fixed value.
      'authentication': steps?['authentication'] ?? 'notObserved',
      'matchmaking': steps?['matchmaking'] ?? 'notObserved',
      'gameSteps': ?steps,
      if (net is Map) 'imageDomain': imageDomain(net),
      if (game is Map && RegExp(r'^[A-Z0-9]{6}$').hasMatch('${game['gameId']}'))
        'game': {
          'gameId': game['gameId'],
          'patchVerification': switch (result['lastPreparation']) {
            'rewindbox' => rewindboxPatch,
            'detected' => detectedWiimmfi,
            _ => 'userDeclaredOfficial',
          },
          if (game['revision'] is int) 'revision': game['revision'],
          if (game['region'] is String &&
              RegExp(r'^[A-Za-z]+$').hasMatch('${game['region']}'))
            'region': game['region'],
        },
      if (net is Map)
        'gameNetwork': {
          for (final key in [
            'dnsResolved',
            'dnsFailed',
            'socketsOpened',
            'socketErrors',
            'tlsHandshakes',
            'tlsCertificateErrors',
            'tlsOtherErrors',
            'timeouts',
            'networkProfiles',
          ])
            if (net[key] is int) key: net[key],
        },
      if (enteredCode != null && RegExp(r'^\d{5,6}$').hasMatch(enteredCode))
        'gameCodeReportedByUser': enteredCode,
    };
  }
}
