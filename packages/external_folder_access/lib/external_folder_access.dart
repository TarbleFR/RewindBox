import 'dart:io';

import 'package:flutter/services.dart';

/// Metadata reported for a file inside a coordinated cloud folder (iCloud Drive
/// or Google Drive accessed through the iOS Files picker).
class CoordinatedCloudFileInfo {
  const CoordinatedCloudFileInfo({
    required this.exists,
    required this.isUbiquitous,
    required this.isDownloaded,
    required this.sizeBytes,
    required this.modifiedMs,
    this.path,
  });

  final bool exists;
  final bool isUbiquitous;
  final bool isDownloaded;
  final int sizeBytes;
  final int modifiedMs;
  final String? path;

  static const CoordinatedCloudFileInfo missing = CoordinatedCloudFileInfo(
    exists: false,
    isUbiquitous: false,
    isDownloaded: false,
    sizeBytes: 0,
    modifiedMs: 0,
  );
}

/// Signing expiration metadata parsed from `embedded.mobileprovision` on iOS.
class AppSigningInfo {
  const AppSigningInfo({
    required this.status,
    this.effectiveExpirationUtc,
    this.profileExpirationUtc,
    this.certificateExpirationUtc,
    this.creationUtc,
    this.teamName,
    this.profileName,
  });

  final String status;
  final String? effectiveExpirationUtc;
  final String? profileExpirationUtc;
  final String? certificateExpirationUtc;
  final String? creationUtc;
  final String? teamName;
  final String? profileName;

  bool get hasExpiration => status == 'ok' && effectiveExpirationUtc != null;

  factory AppSigningInfo.fromMap(Map<Object?, Object?> map) {
    String? nonEmpty(Object? value) {
      if (value is! String) return null;
      final trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    }

    return AppSigningInfo(
      status: nonEmpty(map['status']) ?? 'unavailable',
      effectiveExpirationUtc: nonEmpty(map['effectiveExpirationUtc']),
      profileExpirationUtc: nonEmpty(map['profileExpirationUtc']),
      certificateExpirationUtc: nonEmpty(map['certificateExpirationUtc']),
      creationUtc: nonEmpty(map['creationUtc']),
      teamName: nonEmpty(map['teamName']),
      profileName: nonEmpty(map['profileName']),
    );
  }
}

/// A native failure of the folder picker, or of the access to a folder
/// picked earlier. A cancelled pick is not a failure: the pick methods
/// return `null` for it, and only for it.
///
/// [code] is the native code: `NO_ROOT_VC` (no screen to show the picker
/// on), `BOOKMARK_FAILED` (iOS refused to remember the folder),
/// `RESOLVE_FAILED` / `ACCESS_DENIED` (iOS no longer gives the folder
/// back), or `NOT_ACTIVATED` when a folder that was just picked cannot be
/// reopened and the native side gave no other reason.
class ExternalFolderAccessException implements Exception {
  const ExternalFolderAccessException(this.code, {this.message, this.key});

  final String code;

  /// The system's own description, when it gave one.
  final String? message;

  /// The bookmark slot the failure belongs to.
  final String? key;

  @override
  String toString() {
    final detail = message == null || message!.isEmpty ? '' : ': $message';
    return 'ExternalFolderAccessException($code$detail)';
  }
}

/// Thin Dart wrapper around the native iOS folder-bookmark plugin.
///
/// All methods are no-ops (return null) on platforms other than iOS, so
/// call sites don't need to guard on `Platform.isIOS` themselves — on
/// desktop/Android, NeoStation already has real filesystem/SAF access and
/// has no use for this.
class ExternalFolderAccess {
  ExternalFolderAccess._();

  static const MethodChannel _channel = MethodChannel(
    'neostation/external_folder_access',
  );

  /// Bookmark slot used when a caller doesn't name one. Several folders can
  /// be linked independently by passing a different [key] (e.g. `'armsx2'`),
  /// each stored under its own security-scoped bookmark natively. This
  /// default maps to the plugin's original single-bookmark storage key, so
  /// a folder linked before multi-bookmark support still resolves.
  static const String defaultBookmarkKey = 'retroarch';

  /// Tests only: stands for `Platform.isIOS`.
  static bool? debugIsIosOverride;

  /// Tests only: replaces the native `getAppSigningInfo` platform call.
  static Future<AppSigningInfo?> Function()? debugAppSigningInfoOverride;

  static bool get _isIos => debugIsIosOverride ?? Platform.isIOS;

  /// Reads the embedded iOS provisioning profile expiration metadata.
  /// Returns `null` on non-iOS platforms.
  static Future<AppSigningInfo?> getAppSigningInfo() async {
    final override = debugAppSigningInfoOverride;
    if (override != null) return override();
    if (!_isIos) return null;
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'getAppSigningInfo',
      );
      if (raw == null) return const AppSigningInfo(status: 'unavailable');
      return AppSigningInfo.fromMap(raw);
    } on PlatformException {
      return const AppSigningInfo(status: 'unavailable');
    } on MissingPluginException {
      return const AppSigningInfo(status: 'unavailable');
    }
  }

  static final Map<String, ExternalFolderAccessException> _resolveFailures =
      <String, ExternalFolderAccessException>{};

  /// Why the folder saved under [key] was not given back by the last
  /// [resolveBookmarkedFolder]. `null` when it opened, or when no folder is
  /// saved under that key (nothing was refused then).
  static ExternalFolderAccessException? resolveFailure({
    String key = defaultBookmarkKey,
  }) => _resolveFailures[key];

  /// Presents the system folder picker — which can browse into any app's
  /// exposed "On My iPhone" location, e.g. RetroArch's — and persists a
  /// security-scoped bookmark for the picked folder so it stays accessible
  /// across app relaunches.
  ///
  /// Returns the picked folder's absolute path, or `null` if the user
  /// cancelled or this isn't iOS. A pick that failed throws an
  /// [ExternalFolderAccessException]: a failure used to be reported as
  /// `null` too, so the user saw nothing happen and could not tell why.
  static Future<String?> pickAndBookmarkFolder({
    String key = defaultBookmarkKey,
  }) async {
    if (!_isIos) return null;
    try {
      return await _channel.invokeMethod<String>('pickAndBookmarkFolder', {
        'key': key,
      });
    } on PlatformException catch (error) {
      throw ExternalFolderAccessException(
        error.code,
        message: error.message,
        key: key,
      );
    }
  }

  /// Picks a folder, stores its bookmark, then immediately re-resolves that
  /// bookmark so the returned path is security-scoped for the current app
  /// session.
  ///
  /// The document picker only grants access while its native callback is
  /// running. Callers that scan the returned path must use this method rather
  /// than [pickAndBookmarkFolder], otherwise the first scan can see an empty
  /// directory until NeoStation is restarted and the bookmark is resolved at
  /// startup.
  static Future<String?> pickAndActivateFolder({
    String key = defaultBookmarkKey,
  }) async {
    final picked = await pickAndBookmarkFolder(key: key);
    if (picked == null) return null;

    final resolved = await resolveBookmarkedFolder(key: key);
    if (resolved == null) {
      throw resolveFailure(key: key) ??
          ExternalFolderAccessException('NOT_ACTIVATED', key: key);
    }
    return resolved;
  }

  /// Resolves the folder previously bookmarked under [key] (if any) and
  /// starts security-scoped access to it for this app session.
  ///
  /// Returns the folder's absolute path, or `null` if no folder has been
  /// linked under that key yet (or this isn't iOS). `null` is also returned
  /// when iOS does not give a saved folder back; [resolveFailure] then holds
  /// the reason, so the caller can tell "never linked" from "access lost".
  static Future<String?> resolveBookmarkedFolder({
    String key = defaultBookmarkKey,
  }) async {
    if (!_isIos) return null;
    try {
      final folder = await _channel.invokeMethod<String>(
        'resolveBookmarkedFolder',
        {'key': key},
      );
      _resolveFailures.remove(key);
      return folder;
    } on PlatformException catch (error) {
      _resolveFailures[key] = ExternalFolderAccessException(
        error.code,
        message: error.message,
        key: key,
      );
      return null;
    }
  }

  /// Gives the folder saved under [from] to the slot [to]; [from] is left
  /// empty and the folder stays open. Returns whether [from] held a folder.
  ///
  /// A pick stores its folder at once: picking into a spare slot and moving
  /// it only when the user confirms leaves the slot in use untouched when
  /// they back out.
  static Future<bool> moveBookmark({
    required String from,
    required String to,
  }) async {
    if (!_isIos) return false;
    try {
      final moved = await _channel.invokeMethod<bool>('moveBookmark', {
        'from': from,
        'to': to,
      });
      if (moved == true) {
        final failure = _resolveFailures.remove(from);
        _resolveFailures.remove(to);
        if (failure != null) _resolveFailures[to] = failure;
      }
      return moved ?? false;
    } on PlatformException catch (error) {
      throw ExternalFolderAccessException(
        error.code,
        message: error.message,
        key: to,
      );
    }
  }

  /// Removes a file while the native bookmark grant is active. Native errors
  /// intentionally propagate so SQLite/UI cannot claim an unsuccessful delete.
  static Future<void> deleteGameFile(String filePath) async {
    if (!Platform.isIOS) throw UnsupportedError('iOS file deletion only');
    await _channel.invokeMethod<void>('deleteGameFile', {'path': filePath});
  }

  /// Forgets the folder linked under [key]. The next call to
  /// [resolveBookmarkedFolder] with the same key returns `null` until a new
  /// folder is picked via [pickAndBookmarkFolder]. Other keys are
  /// untouched.
  static Future<void> clearBookmark({String key = defaultBookmarkKey}) async {
    if (!_isIos) return;
    _resolveFailures.remove(key);
    try {
      await _channel.invokeMethod<void>('clearBookmark', {'key': key});
    } on PlatformException {
      // Nothing meaningful to recover here — worst case the bookmark
      // lingers and a future resolve attempt fails, which is handled.
    }
  }

  static String _validateCloudRelativePath(String relativePath) {
    if (relativePath.isEmpty ||
        relativePath.startsWith('/') ||
        relativePath.contains('\\') ||
        relativePath.contains('\x00')) {
      throw const ExternalFolderAccessException(
        'INVALID_PATH',
        message: 'Invalid relative cloud path.',
      );
    }
    final segments = relativePath.split('/');
    for (final segment in segments) {
      if (segment.isEmpty || segment == '.' || segment == '..') {
        throw const ExternalFolderAccessException(
          'INVALID_PATH',
          message: 'Invalid relative cloud path.',
        );
      }
    }
    return relativePath;
  }

  static String _joinLocalPath(String root, String cleanRelativePath) {
    final sep = Platform.pathSeparator;
    final trimmedRoot = root.endsWith(sep)
        ? root.substring(0, root.length - sep.length)
        : root;
    final relative = sep == '/'
        ? cleanRelativePath
        : cleanRelativePath.replaceAll('/', sep);
    return '$trimmedRoot$sep$relative';
  }

  /// Inspects a file inside the bookmarked cloud folder using
  /// `NSFileCoordinator`-safe metadata on iOS (recognizing `.icloud`
  /// placeholders without blocking UI). Outside iOS (or in tests), uses
  /// [fallbackDirectoryPath] directly.
  static Future<CoordinatedCloudFileInfo> coordinatedInspectFile({
    required String key,
    required String relativePath,
    String? fallbackDirectoryPath,
  }) async {
    final clean = _validateCloudRelativePath(relativePath);
    if (!_isIos) {
      if (fallbackDirectoryPath == null || fallbackDirectoryPath.isEmpty) {
        return CoordinatedCloudFileInfo.missing;
      }
      final file = File(_joinLocalPath(fallbackDirectoryPath, clean));
      if (!await file.exists()) return CoordinatedCloudFileInfo.missing;
      final stat = await file.stat();
      return CoordinatedCloudFileInfo(
        exists: true,
        isUbiquitous: false,
        isDownloaded: true,
        sizeBytes: stat.size,
        modifiedMs: stat.modified.millisecondsSinceEpoch,
        path: file.path,
      );
    }
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'coordinatedInspectFile',
        {'key': key, 'relativePath': clean},
      );
      if (raw == null || raw['exists'] != true) {
        return CoordinatedCloudFileInfo.missing;
      }
      return CoordinatedCloudFileInfo(
        exists: true,
        isUbiquitous: raw['isUbiquitous'] == true,
        isDownloaded: raw['isDownloaded'] != false,
        sizeBytes: (raw['sizeBytes'] as num?)?.toInt() ?? 0,
        modifiedMs: (raw['modifiedMs'] as num?)?.toInt() ?? 0,
        path: raw['path']?.toString(),
      );
    } on PlatformException catch (error) {
      throw ExternalFolderAccessException(
        error.code,
        message: error.message,
        key: key,
      );
    }
  }

  /// Atomically replaces [relativePath] inside the bookmarked cloud folder
  /// with a copy of [sourcePath]. On iOS this runs on a background queue under
  /// `NSFileCoordinator(..., options: .forReplacing)` so the old backup stays
  /// intact if the copy fails.
  static Future<bool> coordinatedReplaceFile({
    required String key,
    required String relativePath,
    required String sourcePath,
    String? fallbackDirectoryPath,
  }) async {
    final clean = _validateCloudRelativePath(relativePath);
    if (!_isIos) {
      if (fallbackDirectoryPath == null || fallbackDirectoryPath.isEmpty) {
        throw const ExternalFolderAccessException(
          'UNAVAILABLE',
          message: 'No cloud destination directory is configured.',
        );
      }
      final source = File(sourcePath);
      final target = File(_joinLocalPath(fallbackDirectoryPath, clean));
      await target.parent.create(recursive: true);
      final temp = File(
        '${target.path}.rewindbox-tmp-${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        await source.copy(temp.path);
        if (await target.exists()) {
          await target.delete();
        }
        await temp.rename(target.path);
        return true;
      } finally {
        if (await temp.exists()) {
          try {
            await temp.delete();
          } catch (_) {}
        }
      }
    }
    try {
      return await _channel.invokeMethod<bool>('coordinatedReplaceFile', {
            'key': key,
            'relativePath': clean,
            'sourcePath': sourcePath,
          }) ??
          false;
    } on PlatformException catch (error) {
      throw ExternalFolderAccessException(
        error.code,
        message: error.message,
        key: key,
      );
    }
  }

  /// Copies [relativePath] out of the bookmarked cloud folder to
  /// [destinationPath], coordinating with iCloud Drive / Google Drive on iOS
  /// so evicted items materialize before reading.
  static Future<String> coordinatedCopyOutFile({
    required String key,
    required String relativePath,
    required String destinationPath,
    String? fallbackDirectoryPath,
  }) async {
    final clean = _validateCloudRelativePath(relativePath);
    if (!_isIos) {
      if (fallbackDirectoryPath == null || fallbackDirectoryPath.isEmpty) {
        throw const ExternalFolderAccessException(
          'UNAVAILABLE',
          message: 'No cloud destination directory is configured.',
        );
      }
      final source = File(_joinLocalPath(fallbackDirectoryPath, clean));
      final destination = File(destinationPath);
      await destination.parent.create(recursive: true);
      if (await destination.exists()) {
        await destination.delete();
      }
      await source.copy(destination.path);
      return destination.path;
    }
    try {
      final copied = await _channel.invokeMethod<String>(
        'coordinatedCopyOutFile',
        {
          'key': key,
          'relativePath': clean,
          'destinationPath': destinationPath,
        },
      );
      if (copied == null || copied.isEmpty) {
        throw ExternalFolderAccessException(
          'CLOUD_READ_FAILED',
          message: 'Cloud copy returned no destination path.',
          key: key,
        );
      }
      return copied;
    } on PlatformException catch (error) {
      throw ExternalFolderAccessException(
        error.code,
        message: error.message,
        key: key,
      );
    }
  }

  /// Removes [relativePath] from the bookmarked cloud folder if it exists.
  /// Returns `true` when an existing file (or iCloud placeholder) was removed.
  static Future<bool> coordinatedDeleteFile({
    String key = defaultBookmarkKey,
    required String relativePath,
    String? fallbackDirectoryPath,
  }) async {
    final clean = _validateCloudRelativePath(relativePath);
    if (!_isIos) {
      if (fallbackDirectoryPath == null || fallbackDirectoryPath.isEmpty) {
        return false;
      }
      final target = File(_joinLocalPath(fallbackDirectoryPath, clean));
      if (!await target.exists()) return false;
      await target.delete();
      return true;
    }
    try {
      final deleted = await _channel.invokeMethod<bool>(
        'coordinatedDeleteFile',
        {
          'key': key,
          'relativePath': clean,
        },
      );
      return deleted == true;
    } on PlatformException catch (error) {
      throw ExternalFolderAccessException(
        error.code,
        message: error.message,
        key: key,
      );
    }
  }

  /// Presents the native iOS system authentication browser sheet
  /// (`ASWebAuthenticationSession`) for OAuth 2.0 PKCE flows and returns the
  /// callback URL string, or `null` if the user cancelled or this isn't iOS.
  static Future<String?> authenticateWebSession({
    required String url,
    required String callbackScheme,
  }) async {
    if (!_isIos) return null;
    try {
      return await _channel.invokeMethod<String>('authenticateWebSession', {
        'url': url,
        'callbackScheme': callbackScheme,
      });
    } on PlatformException catch (error) {
      throw ExternalFolderAccessException(
        error.code,
        message: error.message,
      );
    }
  }

  /// Presents Apple's Files export sheet (`forExporting`, `asCopy: true`),
  /// where third-party providers such as Google Drive are enabled even when
  /// folder picking is greyed out. Returns `true` if the user completed the
  /// export, or `false` when cancelled or outside iOS.
  static Future<bool> exportFile(String sourcePath) async {
    if (!_isIos) return false;
    try {
      final exported = await _channel.invokeMethod<bool>('exportFile', {
        'sourcePath': sourcePath,
      });
      return exported == true;
    } on PlatformException catch (error) {
      throw ExternalFolderAccessException(
        error.code,
        message: error.message,
      );
    }
  }

  /// Presents iOS's genuine "Open In" menu for [filePath] — a different API
  /// from the general Share Sheet (see the `share_plus` package, used
  /// elsewhere in NeoStation). "Open In" hands the file to an app that
  /// declared itself able to *own*/import that document type, which is the
  /// traditional "here's a file, please open it" flow, as opposed to
  /// "here's some content, do something with it" (sharing). Returns `true`
  /// if the menu was presented, `false`/`null` otherwise (including on
  /// non-iOS platforms, where this is a no-op).
  static Future<bool?> openInMenu(String filePath) async {
    if (!Platform.isIOS) return null;
    try {
      return await _channel.invokeMethod<bool>('openInMenu', {
        'path': filePath,
      });
    } on PlatformException {
      return null;
    }
  }

  /// Opens an arbitrary URL string on iOS without round-tripping through
  /// Dart's [Uri] class. This matters for custom URL schemes whose handler
  /// (incorrectly, but in practice) treats the host as case-sensitive, e.g.
  /// MeloNX expects `melonx://gameInfo?...`. Dart normalizes URI hosts to
  /// lowercase (`gameinfo`), so passing the raw string through the native
  /// side preserves the exact spelling expected by the target app.
  static Future<bool?> openRawUrl(String url) async {
    if (!Platform.isIOS) return null;
    try {
      return await _channel.invokeMethod<bool>('openRawUrl', {'url': url});
    } on PlatformException {
      return false;
    }
  }

  /// Sends one library/game URL while NeoStation is in the foreground.
  /// No preliminary app-opening URL is sent before the actual request.
  /// True means only that iOS accepted the functional URL, not that a game
  /// launched or that a library callback arrived.
  static Future<bool> openRetroArchUrl(
    String url, {
    bool preserveErrors = false,
  }) async {
    if (!Platform.isIOS) return false;
    try {
      return await _channel.invokeMethod<bool>('openRetroArchUrl', {
            'url': url,
            'reportErrors': preserveErrors,
          }) ??
          false;
    } on PlatformException {
      if (preserveErrors) rethrow;
      return false;
    }
  }

  /// Computes a file SHA-256 natively on a background queue. This avoids
  /// blocking Flutter while file identifiers are prepared for large ROMs.
  static Future<String?> sha256File(String filePath) async {
    if (!Platform.isIOS) return null;
    try {
      return await _channel.invokeMethod<String>('sha256File', {
        'path': filePath,
      });
    } on PlatformException {
      return null;
    }
  }

  /// Configures NeoStation's native iOS audio session for UI/game-front-end
  /// sounds: the hardware Ring/Silent switch mutes playback and audio may mix
  /// with other apps. This is called after SoLoud initializes because its
  /// backend can otherwise choose an audio-session category that ignores the
  /// Silent switch.
  static Future<bool?> configureAudioSessionForSilentMode() async {
    if (!Platform.isIOS) return null;
    try {
      return await _channel.invokeMethod<bool>(
        'configureAudioSessionForSilentMode',
      );
    } on PlatformException {
      return false;
    }
  }

  /// Opens one StikDebug `enable-jit` request immediately while NeoStation is
  /// foregrounded. It schedules no UIApplication work after NeoStation is
  /// backgrounded.
  static Future<bool?> openJitRequest({
    required String targetBaseBundleId,
    String scriptName = 'universal.js',
    String? scriptDataBase64Url,
    String debugFileName = 'jit_request_debug.txt',
  }) async {
    if (!Platform.isIOS) return null;
    try {
      return await _channel.invokeMethod<bool>('openJitRequest', {
        'targetBaseBundleId': targetBaseBundleId,
        'scriptName': scriptName,
        'scriptData': ?scriptDataBase64Url,
        'debugFileName': debugFileName,
      });
    } on PlatformException {
      return false;
    }
  }

  /// Registers a callback for URLs opened while the app is running — e.g.
  /// RetroArch calling back via `neostation://retroarch?games=<base64url>`
  /// after a library export request. Replaces the app_links package for
  /// this single use case, since the native side already forwards
  /// `application(_:open:options:)` through this same channel (see
  /// ExternalFolderAccessPlugin.swift).
  ///
  /// Only one listener is supported at a time; calling this again replaces
  /// the previous one. No-op on non-iOS platforms.
  static void setIncomingUrlListener(void Function(Uri uri) onUrl) {
    if (!Platform.isIOS) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onIncomingUrl' && call.arguments is String) {
        final uri = Uri.tryParse(call.arguments as String);
        if (uri != null) onUrl(uri);
      }
      return null;
    });
    // The listener is in place before native code drains cold-start URLs.
    _channel
        .invokeMethod<void>('incomingUrlReady')
        .catchError((Object error) {});
  }
}
