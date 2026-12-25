import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:external_folder_access/external_folder_access.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'logger_service.dart';

/// Connected Google Drive account metadata.
class GoogleDriveAccount {
  const GoogleDriveAccount({
    required this.email,
    required this.clientId,
  });

  final String email;
  final String clientId;
}

/// File metadata returned by Google Drive API v3.
class GoogleDriveFileInfo {
  const GoogleDriveFileInfo({
    required this.id,
    required this.name,
    required this.sizeBytes,
    required this.modifiedTime,
  });

  final String id;
  final String name;
  final int sizeBytes;
  final String modifiedTime;
}

/// Typed exception surfaced by [RewindBoxGoogleDriveService].
class GoogleDriveException implements Exception {
  const GoogleDriveException(this.code, [this.detail = '']);

  final String code;
  final String detail;

  @override
  String toString() => detail.isEmpty
      ? 'GoogleDriveException($code)'
      : 'GoogleDriveException($code: $detail)';
}

class _GoogleTokens {
  const _GoogleTokens({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAtMs,
    required this.email,
    required this.clientId,
  });

  final String accessToken;
  final String refreshToken;
  final int expiresAtMs;
  final String email;
  final String clientId;

  bool get isExpiringSoon =>
      DateTime.now().millisecondsSinceEpoch >= expiresAtMs - 60000;

  Map<String, Object?> toJson() => <String, Object?>{
    'accessToken': accessToken,
    'refreshToken': refreshToken,
    'expiresAtMs': expiresAtMs,
    'email': email,
    'clientId': clientId,
  };

  factory _GoogleTokens.fromJson(Map<String, dynamic> json) => _GoogleTokens(
    accessToken: json['accessToken']?.toString() ?? '',
    refreshToken: json['refreshToken']?.toString() ?? '',
    expiresAtMs: (json['expiresAtMs'] as num?)?.toInt() ?? 0,
    email: json['email']?.toString() ?? '',
    clientId: json['clientId']?.toString() ?? '',
  );
}

/// Native Google Drive API v3 client for RewindBox Center using OAuth 2.0 PKCE
/// via `ASWebAuthenticationSession` and the non-sensitive `drive.file` scope.
///
/// Works on SideStore/AltStore sideloaded builds with zero paid Apple
/// entitlements, zero client secret, and zero backend server. Tokens are kept
/// locally inside the iOS Keychain via [FlutterSecureStorage].
///
/// NOTE: Deliberately does NOT import `lib/services/storage/`.
abstract final class RewindBoxGoogleDriveService {
  static final _log = LoggerService.instance;

  /// Built-in public Google Cloud OAuth iOS Client ID (can still be overridden
  /// via `--dart-define=REWINDBOX_GOOGLE_DRIVE_CLIENT_ID=<id>.apps.googleusercontent.com`).
  static const String builtInClientId = String.fromEnvironment(
    'REWINDBOX_GOOGLE_DRIVE_CLIENT_ID',
    defaultValue:
        '855356998184-9dvn0qt2806dvnf1jkfmh3kue44hognh.apps.googleusercontent.com',
  );

  /// Kept under `rewindbox_center.` so it is automatically excluded from
  /// exported Cloud backups.
  static const String _prefCustomClientId = 'rewindbox_center.google_client_id';
  static const String _secureTokensKey =
      'rewindbox_center_google_drive_tokens_v1';

  static const String backupFolderName = 'RewindBox Backup';
  static const String _scopes =
      'https://www.googleapis.com/auth/drive.file openid email';
  static const String _clientIdSuffix = '.apps.googleusercontent.com';
  static final RegExp _prefixPattern = RegExp(r'^[A-Za-z0-9._-]+$');

  /// Exact multiple of Google Drive's required 256 KiB resumable chunk size.
  static const int _chunkSizeBytes = 4 * 1024 * 1024;

  static const FlutterSecureStorage _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(resetOnError: false, migrateWithBackup: true),
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );

  @visibleForTesting
  static http.Client Function() httpClientFactory = http.Client.new;

  // ---------------------------------------------------------------------------
  // Client ID & redirect URI helpers
  // ---------------------------------------------------------------------------

  static bool isValidIosClientId(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || !trimmed.endsWith(_clientIdSuffix)) return false;
    final prefix = trimmed.substring(0, trimmed.length - _clientIdSuffix.length);
    return prefix.isNotEmpty && _prefixPattern.hasMatch(prefix);
  }

  static String reversedClientIdScheme(String clientId) {
    final trimmed = clientId.trim();
    final prefix = trimmed.substring(0, trimmed.length - _clientIdSuffix.length);
    return 'com.googleusercontent.apps.$prefix';
  }

  static String redirectUri(String clientId) =>
      '${reversedClientIdScheme(clientId)}:/oauth2redirect';

  static Future<String> resolveClientId() async {
    if (isValidIosClientId(builtInClientId)) return builtInClientId.trim();
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(_prefCustomClientId)?.trim() ?? '';
    return isValidIosClientId(stored) ? stored : '';
  }

  static Future<void> setCustomClientId(String clientId) async {
    final trimmed = clientId.trim();
    if (!isValidIosClientId(trimmed)) {
      throw const GoogleDriveException('invalidClientId');
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefCustomClientId, trimmed);
  }

  // ---------------------------------------------------------------------------
  // Secure token storage
  // ---------------------------------------------------------------------------

  static Future<_GoogleTokens?> _readTokens() async {
    try {
      final raw = await _storage.read(key: _secureTokensKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final tokens = _GoogleTokens.fromJson(Map<String, dynamic>.from(decoded));
      if (tokens.accessToken.isEmpty && tokens.refreshToken.isEmpty) {
        return null;
      }
      return tokens;
    } catch (error) {
      _log.w('RewindBox Google Drive: could not read tokens: $error');
      return null;
    }
  }

  static Future<void> _writeTokens(_GoogleTokens tokens) async {
    await _storage.write(
      key: _secureTokensKey,
      value: jsonEncode(tokens.toJson()),
    );
  }

  static Future<void> _clearTokens() async {
    try {
      await _storage.delete(key: _secureTokensKey);
    } catch (error) {
      _log.w('RewindBox Google Drive: could not clear tokens: $error');
    }
  }

  static Future<bool> hasStoredSession() async => (await _readTokens()) != null;

  static Future<String> currentEmail() async =>
      (await _readTokens())?.email ?? '';

  // ---------------------------------------------------------------------------
  // OAuth 2.0 PKCE
  // ---------------------------------------------------------------------------

  static String _randomBase64Url(int byteLength) {
    final random = Random.secure();
    final bytes = List<int>.generate(byteLength, (_) => random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static String _pkceChallenge(String verifier) {
    final digest = sha256.convert(ascii.encode(verifier));
    return base64UrlEncode(digest.bytes).replaceAll('=', '');
  }

  /// Signs in to Google Drive (`drive.file`) via `ASWebAuthenticationSession`
  /// with PKCE. Returns `null` when the user cancels sign-in.
  static Future<GoogleDriveAccount?> signIn({String? customClientId}) async {
    if (customClientId != null && customClientId.trim().isNotEmpty) {
      await setCustomClientId(customClientId);
    }
    final clientId = await resolveClientId();
    if (clientId.isEmpty) {
      throw const GoogleDriveException('clientIdMissing');
    }

    final scheme = reversedClientIdScheme(clientId);
    final redirect = redirectUri(clientId);
    final verifier = _randomBase64Url(32);
    final state = _randomBase64Url(24);
    final challenge = _pkceChallenge(verifier);

    final authUri = Uri.https('accounts.google.com', '/o/oauth2/v2/auth', {
      'client_id': clientId,
      'redirect_uri': redirect,
      'response_type': 'code',
      'scope': _scopes,
      'code_challenge': challenge,
      'code_challenge_method': 'S256',
      'state': state,
      'access_type': 'offline',
      'prompt': 'consent',
    });

    final String? callbackRaw;
    try {
      callbackRaw = await ExternalFolderAccess.authenticateWebSession(
        url: authUri.toString(),
        callbackScheme: scheme,
      );
    } on ExternalFolderAccessException catch (error) {
      throw GoogleDriveException(
        'authFailed',
        error.message ?? error.code,
      );
    }
    if (callbackRaw == null || callbackRaw.isEmpty) return null;

    final callback = Uri.tryParse(callbackRaw);
    if (callback == null) {
      throw const GoogleDriveException('authFailed', 'Invalid OAuth callback URL.');
    }
    final authError = callback.queryParameters['error'];
    if (authError != null && authError.isNotEmpty) {
      if (authError == 'access_denied') return null;
      throw GoogleDriveException('authFailed', authError);
    }
    final returnedState = callback.queryParameters['state'];
    if (returnedState != state) {
      throw const GoogleDriveException('authFailed', 'OAuth state mismatch.');
    }
    final code = callback.queryParameters['code'];
    if (code == null || code.isEmpty) {
      throw const GoogleDriveException('authFailed', 'Missing authorization code.');
    }

    final client = httpClientFactory();
    try {
      final tokenResponse = await client.post(
        Uri.https('oauth2.googleapis.com', '/token'),
        headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {
          'grant_type': 'authorization_code',
          'client_id': clientId,
          'code': code,
          'code_verifier': verifier,
          'redirect_uri': redirect,
        },
      );
      final tokenJson = _decodeJsonMap(tokenResponse.body);
      if (tokenResponse.statusCode < 200 || tokenResponse.statusCode >= 300) {
        final detail =
            tokenJson?['error_description']?.toString() ??
            tokenJson?['error']?.toString() ??
            'HTTP ${tokenResponse.statusCode}';
        throw GoogleDriveException('authFailed', detail);
      }

      final accessToken = tokenJson?['access_token']?.toString() ?? '';
      final refreshToken = tokenJson?['refresh_token']?.toString() ?? '';
      final expiresIn = (tokenJson?['expires_in'] as num?)?.toInt() ?? 3600;
      if (accessToken.isEmpty) {
        throw const GoogleDriveException('authFailed', 'Missing access token.');
      }

      final email = await _fetchUserEmail(client, accessToken);
      final expiresAtMs =
          DateTime.now().millisecondsSinceEpoch + (expiresIn * 1000);
      await _writeTokens(
        _GoogleTokens(
          accessToken: accessToken,
          refreshToken: refreshToken,
          expiresAtMs: expiresAtMs,
          email: email,
          clientId: clientId,
        ),
      );
      return GoogleDriveAccount(email: email, clientId: clientId);
    } finally {
      client.close();
    }
  }

  static Future<String> _fetchUserEmail(
    http.Client client,
    String accessToken,
  ) async {
    try {
      final response = await client.get(
        Uri.https('www.googleapis.com', '/oauth2/v2/userinfo'),
        headers: {'Authorization': 'Bearer $accessToken'},
      );
      if (response.statusCode == 200) {
        final map = _decodeJsonMap(response.body);
        final email = map?['email']?.toString().trim() ?? '';
        if (email.isNotEmpty) return email;
      }
    } catch (_) {
      // Best effort: account label falls back to "Google Drive".
    }
    return 'Google Drive';
  }

  static Future<String> _getValidAccessToken({
    bool forceRefresh = false,
  }) async {
    final tokens = await _readTokens();
    if (tokens == null) {
      throw const GoogleDriveException('accessLost', 'Not signed in to Google Drive.');
    }
    if (!forceRefresh &&
        tokens.accessToken.isNotEmpty &&
        !tokens.isExpiringSoon) {
      return tokens.accessToken;
    }
    if (tokens.refreshToken.isEmpty) {
      await _clearTokens();
      throw const GoogleDriveException(
        'accessLost',
        'Google Drive session expired. Please sign in again.',
      );
    }

    final clientId = tokens.clientId.isNotEmpty
        ? tokens.clientId
        : await resolveClientId();
    if (clientId.isEmpty) {
      throw const GoogleDriveException('clientIdMissing');
    }

    final client = httpClientFactory();
    try {
      final response = await client.post(
        Uri.https('oauth2.googleapis.com', '/token'),
        headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {
          'grant_type': 'refresh_token',
          'client_id': clientId,
          'refresh_token': tokens.refreshToken,
        },
      );
      final json = _decodeJsonMap(response.body);
      if (response.statusCode == 400 || response.statusCode == 401) {
        final errorCode = json?['error']?.toString() ?? '';
        if (errorCode == 'invalid_grant' || response.statusCode == 401) {
          await _clearTokens();
          throw const GoogleDriveException(
            'accessLost',
            'Google Drive access expired or was revoked.',
          );
        }
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final detail =
            json?['error_description']?.toString() ??
            json?['error']?.toString() ??
            'HTTP ${response.statusCode}';
        throw GoogleDriveException('driveError', detail);
      }

      final newAccessToken = json?['access_token']?.toString() ?? '';
      final expiresIn = (json?['expires_in'] as num?)?.toInt() ?? 3600;
      if (newAccessToken.isEmpty) {
        throw const GoogleDriveException('driveError', 'Refresh returned no token.');
      }
      final updated = _GoogleTokens(
        accessToken: newAccessToken,
        refreshToken: json?['refresh_token']?.toString().isNotEmpty == true
            ? json!['refresh_token'].toString()
            : tokens.refreshToken,
        expiresAtMs: DateTime.now().millisecondsSinceEpoch + (expiresIn * 1000),
        email: tokens.email,
        clientId: clientId,
      );
      await _writeTokens(updated);
      return updated.accessToken;
    } finally {
      client.close();
    }
  }

  /// Signs out from Google Drive, revoking the stored token best-effort and
  /// removing it from the Keychain.
  static Future<void> signOut() async {
    final tokens = await _readTokens();
    if (tokens != null) {
      final tokenToRevoke = tokens.refreshToken.isNotEmpty
          ? tokens.refreshToken
          : tokens.accessToken;
      if (tokenToRevoke.isNotEmpty) {
        final client = httpClientFactory();
        try {
          await client.post(
            Uri.https('oauth2.googleapis.com', '/revoke'),
            headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
            body: {'token': tokenToRevoke},
          );
        } catch (_) {
          // Best-effort revocation; local deletion still signs out cleanly.
        } finally {
          client.close();
        }
      }
    }
    await _clearTokens();
  }

  // ---------------------------------------------------------------------------
  // Drive API v3 helpers
  // ---------------------------------------------------------------------------

  static Map<String, dynamic>? _decodeJsonMap(String body) {
    if (body.isEmpty) return null;
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } on FormatException {
      return null;
    }
    return null;
  }

  static String _escapeDriveQuery(String value) =>
      value.replaceAll('\\', '\\\\').replaceAll("'", "\\'");

  static Future<T> _authorized<T>(
    Future<T> Function(String accessToken) action,
  ) async {
    final token = await _getValidAccessToken();
    try {
      return await action(token);
    } on _UnauthorizedDriveException {
      final refreshed = await _getValidAccessToken(forceRefresh: true);
      try {
        return await action(refreshed);
      } on _UnauthorizedDriveException {
        await _clearTokens();
        throw const GoogleDriveException(
          'accessLost',
          'Google Drive session expired. Please sign in again.',
        );
      }
    }
  }

  static String _driveErrorDetail(http.Response response) {
    final map = _decodeJsonMap(response.body);
    final err = map?['error'];
    if (err is Map && err['message'] != null) {
      return err['message'].toString();
    }
    return 'HTTP ${response.statusCode}';
  }

  static Future<String?> _findBackupFolderId(
    http.Client client,
    String accessToken,
  ) async {
    final query =
        "name = '${_escapeDriveQuery(backupFolderName)}' "
        "and mimeType = 'application/vnd.google-apps.folder' "
        'and trashed = false';
    final uri = Uri.https('www.googleapis.com', '/drive/v3/files', {
      'q': query,
      'fields': 'files(id,name)',
      'orderBy': 'modifiedTime desc',
      'pageSize': '5',
      'spaces': 'drive',
    });
    final response = await client.get(
      uri,
      headers: {'Authorization': 'Bearer $accessToken'},
    );
    if (response.statusCode == 401) throw const _UnauthorizedDriveException();
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw GoogleDriveException('driveError', _driveErrorDetail(response));
    }
    final map = _decodeJsonMap(response.body);
    final files = map?['files'];
    if (files is List && files.isNotEmpty && files.first is Map) {
      final id = (files.first as Map)['id']?.toString() ?? '';
      if (id.isNotEmpty) return id;
    }
    return null;
  }

  static Future<String> _findOrCreateBackupFolder(
    http.Client client,
    String accessToken,
  ) async {
    final existing = await _findBackupFolderId(client, accessToken);
    if (existing != null) return existing;

    final response = await client.post(
      Uri.https('www.googleapis.com', '/drive/v3/files', {'fields': 'id'}),
      headers: {
        'Authorization': 'Bearer $accessToken',
        'Content-Type': 'application/json; charset=UTF-8',
      },
      body: jsonEncode({
        'name': backupFolderName,
        'mimeType': 'application/vnd.google-apps.folder',
      }),
    );
    if (response.statusCode == 401) throw const _UnauthorizedDriveException();
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw GoogleDriveException('driveError', _driveErrorDetail(response));
    }
    final map = _decodeJsonMap(response.body);
    final id = map?['id']?.toString() ?? '';
    if (id.isEmpty) {
      throw const GoogleDriveException(
        'driveError',
        'Google Drive returned no folder ID.',
      );
    }
    return id;
  }

  static Future<List<GoogleDriveFileInfo>> _listNamedFiles(
    http.Client client,
    String accessToken,
    String folderId,
    String fileName,
  ) async {
    final query =
        "'${_escapeDriveQuery(folderId)}' in parents "
        "and name = '${_escapeDriveQuery(fileName)}' "
        'and trashed = false';
    final uri = Uri.https('www.googleapis.com', '/drive/v3/files', {
      'q': query,
      'fields': 'files(id,name,size,modifiedTime)',
      'orderBy': 'modifiedTime desc',
      'pageSize': '20',
      'spaces': 'drive',
    });
    final response = await client.get(
      uri,
      headers: {'Authorization': 'Bearer $accessToken'},
    );
    if (response.statusCode == 401) throw const _UnauthorizedDriveException();
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw GoogleDriveException('driveError', _driveErrorDetail(response));
    }
    final map = _decodeJsonMap(response.body);
    final rawFiles = map?['files'];
    if (rawFiles is! List) return const <GoogleDriveFileInfo>[];
    final out = <GoogleDriveFileInfo>[];
    for (final item in rawFiles) {
      if (item is! Map) continue;
      final id = item['id']?.toString() ?? '';
      if (id.isEmpty) continue;
      out.add(
        GoogleDriveFileInfo(
          id: id,
          name: item['name']?.toString() ?? fileName,
          sizeBytes: int.tryParse(item['size']?.toString() ?? '') ?? 0,
          modifiedTime: item['modifiedTime']?.toString() ?? '',
        ),
      );
    }
    return out;
  }

  /// Inspects [fileName] inside the app-owned `RewindBox Backup` Drive folder.
  /// Returns `null` when the folder or file does not exist yet.
  static Future<GoogleDriveFileInfo?> inspectFile(String fileName) {
    return _authorized((accessToken) async {
      final client = httpClientFactory();
      try {
        final folderId = await _findBackupFolderId(client, accessToken);
        if (folderId == null) return null;
        final files = await _listNamedFiles(
          client,
          accessToken,
          folderId,
          fileName,
        );
        return files.firstOrNull;
      } finally {
        client.close();
      }
    });
  }

  /// Atomically replaces [fileName] inside `RewindBox Backup` using Google
  /// Drive v3 resumable upload in 4 MiB chunks. Removes any duplicate older
  /// files with the same name so Drive never accumulates stale backups.
  static Future<bool> replaceFile({
    required String fileName,
    required File sourceFile,
    required String mimeType,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) {
    return _authorized((accessToken) async {
      final totalBytes = await sourceFile.length();
      final client = httpClientFactory();
      try {
        final folderId = await _findOrCreateBackupFolder(client, accessToken);
        final matches = await _listNamedFiles(
          client,
          accessToken,
          folderId,
          fileName,
        );
        final existing = matches.firstOrNull;

        final Uri initUri = existing != null
            ? Uri.https(
                'www.googleapis.com',
                '/upload/drive/v3/files/${existing.id}',
                {'uploadType': 'resumable'},
              )
            : Uri.https(
                'www.googleapis.com',
                '/upload/drive/v3/files',
                {'uploadType': 'resumable'},
              );

        final initRequest = http.Request(
          existing != null ? 'PATCH' : 'POST',
          initUri,
        )
          ..headers['Authorization'] = 'Bearer $accessToken'
          ..headers['Content-Type'] = 'application/json; charset=UTF-8'
          ..headers['X-Upload-Content-Type'] = mimeType
          ..headers['X-Upload-Content-Length'] = totalBytes.toString()
          ..body = jsonEncode(
            existing != null
                ? {'name': fileName}
                : {
                    'name': fileName,
                    'parents': [folderId],
                  },
          );

        final streamedInit = await client.send(initRequest);
        final initResponse = await http.Response.fromStream(streamedInit);
        if (initResponse.statusCode == 401) {
          throw const _UnauthorizedDriveException();
        }
        if (initResponse.statusCode < 200 || initResponse.statusCode >= 300) {
          throw GoogleDriveException(
            'driveError',
            _driveErrorDetail(initResponse),
          );
        }
        final location = initResponse.headers['location'];
        if (location == null || location.isEmpty) {
          throw const GoogleDriveException(
            'driveError',
            'Google Drive did not return a resumable upload URI.',
          );
        }
        final sessionUri = Uri.parse(location);

        if (totalBytes == 0) {
          final response = await client.put(
            sessionUri,
            headers: {
              'Content-Type': mimeType,
              'Content-Range': 'bytes */0',
            },
          );
          if (response.statusCode == 401) {
            throw const _UnauthorizedDriveException();
          }
          if (response.statusCode < 200 || response.statusCode >= 300) {
            throw GoogleDriveException('driveError', _driveErrorDetail(response));
          }
          onProgress?.call(0, 0);
        } else {
          final raf = await sourceFile.open(mode: FileMode.read);
          try {
            var offset = 0;
            while (offset < totalBytes) {
              final endExclusive = min(offset + _chunkSizeBytes, totalBytes);
              final chunkLength = endExclusive - offset;
              final chunkBytes = await raf.read(chunkLength);
              if (chunkBytes.length != chunkLength) {
                throw const GoogleDriveException(
                  'driveError',
                  'Unexpected end of backup file during upload.',
                );
              }
              final rangeHeader =
                  'bytes $offset-${endExclusive - 1}/$totalBytes';
              final response = await client.put(
                sessionUri,
                headers: {
                  'Content-Type': mimeType,
                  'Content-Length': chunkLength.toString(),
                  'Content-Range': rangeHeader,
                },
                body: chunkBytes,
              );
              final isFinal = endExclusive == totalBytes;
              if (response.statusCode == 401) {
                throw const _UnauthorizedDriveException();
              }
              if (isFinal) {
                if (response.statusCode < 200 || response.statusCode >= 300) {
                  throw GoogleDriveException(
                    'driveError',
                    _driveErrorDetail(response),
                  );
                }
              } else {
                if (response.statusCode != 308 &&
                    (response.statusCode < 200 ||
                        response.statusCode >= 300)) {
                  throw GoogleDriveException(
                    'driveError',
                    _driveErrorDetail(response),
                  );
                }
              }
              offset = endExclusive;
              onProgress?.call(offset, totalBytes);
            }
          } finally {
            await raf.close();
          }
        }

        // Clean up any duplicate stale files with the same name.
        if (matches.length > 1) {
          for (final extra in matches.skip(1)) {
            try {
              await client.delete(
                Uri.https('www.googleapis.com', '/drive/v3/files/${extra.id}'),
                headers: {'Authorization': 'Bearer $accessToken'},
              );
            } catch (_) {
              // Best-effort cleanup.
            }
          }
        }

        return existing != null;
      } finally {
        client.close();
      }
    });
  }

  /// Streams [fileName] from `RewindBox Backup` directly into [destinationFile].
  static Future<GoogleDriveFileInfo> downloadFile({
    required String fileName,
    required File destinationFile,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) {
    return _authorized((accessToken) async {
      final client = httpClientFactory();
      try {
        final folderId = await _findBackupFolderId(client, accessToken);
        if (folderId == null) {
          throw const GoogleDriveException('backupMissing');
        }
        final files = await _listNamedFiles(
          client,
          accessToken,
          folderId,
          fileName,
        );
        final info = files.firstOrNull;
        if (info == null) {
          throw const GoogleDriveException('backupMissing');
        }

        final uri = Uri.https(
          'www.googleapis.com',
          '/drive/v3/files/${info.id}',
          {'alt': 'media'},
        );
        final request = http.Request('GET', uri)
          ..headers['Authorization'] = 'Bearer $accessToken';
        final response = await client.send(request);
        if (response.statusCode == 401) {
          throw const _UnauthorizedDriveException();
        }
        if (response.statusCode == 404) {
          throw const GoogleDriveException('backupMissing');
        }
        if (response.statusCode < 200 || response.statusCode >= 300) {
          final body = await response.stream.bytesToString();
          throw GoogleDriveException(
            'driveError',
            body.isEmpty ? 'HTTP ${response.statusCode}' : body,
          );
        }

        await destinationFile.parent.create(recursive: true);
        final sink = destinationFile.openWrite();
        var received = 0;
        final total = response.contentLength ?? info.sizeBytes;
        try {
          await for (final chunk in response.stream) {
            sink.add(chunk);
            received += chunk.length;
            onProgress?.call(received, total);
          }
          await sink.flush();
        } finally {
          await sink.close();
        }
        return info;
      } finally {
        client.close();
      }
    });
  }

  /// Deletes every non-trashed copy of [fileName] inside `RewindBox Backup`.
  /// Returns `true` when at least one matching file was found.
  static Future<bool> deleteFile(String fileName) {
    return _authorized((accessToken) async {
      final client = httpClientFactory();
      try {
        final folderId = await _findBackupFolderId(client, accessToken);
        if (folderId == null) return false;
        final matches = await _listNamedFiles(
          client,
          accessToken,
          folderId,
          fileName,
        );
        if (matches.isEmpty) return false;
        for (final item in matches) {
          final response = await client.delete(
            Uri.https('www.googleapis.com', '/drive/v3/files/${item.id}'),
            headers: {'Authorization': 'Bearer $accessToken'},
          );
          if (response.statusCode == 401) {
            throw const _UnauthorizedDriveException();
          }
          if (response.statusCode == 404) continue;
          if (response.statusCode < 200 || response.statusCode >= 300) {
            throw GoogleDriveException('driveError', _driveErrorDetail(response));
          }
        }
        return true;
      } finally {
        client.close();
      }
    });
  }
}

class _UnauthorizedDriveException implements Exception {
  const _UnauthorizedDriveException();
}
