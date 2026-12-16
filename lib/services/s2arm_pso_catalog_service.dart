import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'logger_service.dart';

@immutable
class S2ArmPsoCatalogEntry {
  const S2ArmPsoCatalogEntry({
    required this.gid,
    required this.file,
    required this.gzSha256,
    required this.gzBytes,
    required this.rawBytes,
    required this.compatRows,
    required this.uniqueStages,
  });

  final String gid;
  final String file;
  final String gzSha256;
  final int gzBytes;
  final int rawBytes;
  final int compatRows;
  final int uniqueStages;

  static S2ArmPsoCatalogEntry? fromJson(String gid, Object? raw) {
    if (raw is! Map) return null;
    final file = raw['file'];
    final sha = raw['gzSha256'];
    final gzBytes = raw['gzBytes'];
    final rawBytes = raw['rawBytes'];
    final compatRows = raw['compatRows'];
    final uniqueStages = raw['uniqueStages'];
    if (file is! String ||
        file.isEmpty ||
        sha is! String ||
        sha.length != 64 ||
        gzBytes is! int ||
        gzBytes <= 0 ||
        rawBytes is! int ||
        rawBytes <= 0) {
      return null;
    }
    return S2ArmPsoCatalogEntry(
      gid: gid,
      file: file,
      gzSha256: sha,
      gzBytes: gzBytes,
      rawBytes: rawBytes,
      compatRows: compatRows is int ? compatRows : 0,
      uniqueStages: uniqueStages is int ? uniqueStages : 0,
    );
  }
}

@immutable
class _PsoCatalogIndex {
  const _PsoCatalogIndex({
    required this.commit,
    required this.baseUrl,
    required this.upstreamFallbackUrl,
    required this.games,
  });

  final String commit;
  final String baseUrl;
  final String upstreamFallbackUrl;
  final Map<String, S2ArmPsoCatalogEntry> games;
}

/// Fetches, SHA-256 verifies, decompresses, and permanently caches per-game Switch 2
/// PSO recipe catalogs from seedds/nxnative (MIT). Zero manual setup, offline-safe once cached.
abstract final class S2ArmPsoCatalogService {
  static const String assetIndexPath = 'assets/data/s2arm_pso_catalog_index.json';
  static const String publishedIndexUrl =
      'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/assets/data/s2arm_pso_catalog_index.json';
  static const int maxIndexBytes = 4 * 1024 * 1024;
  static const int maxPackedBytes = 16 * 1024 * 1024;
  static const int maxExpandedBytes = 128 * 1024 * 1024;
  static final RegExp _gidPattern = RegExp(r'^0400[0-9A-F]{12}$');

  static Future<_PsoCatalogIndex?>? _indexFuture;
  static final Map<String, Future<String?>> _inflight = <String, Future<String?>>{};

  @visibleForTesting
  static Future<String> Function() loadIndexAsset = () => rootBundle.loadString(assetIndexPath);

  @visibleForTesting
  static Future<Directory> Function() catalogRootDirectory = _defaultCatalogRoot;

  @visibleForTesting
  static Future<File> Function() cachedIndexFile = _defaultCachedIndexFile;

  @visibleForTesting
  static Future<Uint8List> Function(Uri uri, Duration timeout) httpGet = _defaultHttpGet;

  @visibleForTesting
  static void resetForTesting() {
    _indexFuture = null;
    _inflight.clear();
  }

  static Future<File> _defaultCachedIndexFile() async {
    final support = await getApplicationSupportDirectory();
    return File(path.join(support.path, 'RewindBox', 'Catalogues', 's2arm_pso_catalog_index.json'));
  }

  static Future<Directory> _defaultCatalogRoot() async {
    Directory base;
    try {
      base = await getLibraryDirectory();
    } on UnsupportedError {
      base = await getApplicationSupportDirectory();
    } on MissingPluginException {
      base = await getApplicationSupportDirectory();
    }
    return Directory(path.join(base.path, 'S2Arm', 'Catalog'));
  }

  static Future<Uint8List> _defaultHttpGet(Uri uri, Duration timeout) =>
      _downloadWithProgress(uri, timeout);

  static Future<Uint8List> _downloadWithProgress(
    Uri uri,
    Duration timeout, {
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final client = http.Client();
    try {
      if (isCancelled?.call() == true) throw const _CatalogCancelled();
      final req = http.Request('GET', uri)..headers['User-Agent'] = 'RewindBox-S2ArmCatalog/1.0';
      final resp = await client.send(req).timeout(timeout);
      if (resp.statusCode != 200) {
        throw HttpException('HTTP ${resp.statusCode}', uri: uri);
      }
      final len = resp.contentLength;
      if (len != null && len > maxPackedBytes) {
        throw FormatException('Catalog exceeds max packed size: $len');
      }
      final totalHint = (len != null && len > 0) ? len : 0;
      onProgress?.call(0, totalHint);
      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.stream.timeout(timeout)) {
        if (isCancelled?.call() == true) throw const _CatalogCancelled();
        if (builder.length + chunk.length > maxPackedBytes) {
          throw const FormatException('Catalog stream exceeded max packed size');
        }
        builder.add(chunk);
        onProgress?.call(builder.length, totalHint);
      }
      return builder.takeBytes();
    } finally {
      client.close();
    }
  }

  static String? normalizeGid(String? gid) {
    if (gid == null) return null;
    final up = gid.trim().toUpperCase();
    return _gidPattern.hasMatch(up) ? up : null;
  }

  static Future<_PsoCatalogIndex?> _loadIndex() => _indexFuture ??= _readIndex();

  static _PsoCatalogIndex? _parseIndex(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map || decoded['schema'] != 1) return null;
    final source = decoded['source'];
    final baseUrl = decoded['baseUrl'];
    final fallback = decoded['upstreamFallbackUrl'];
    final rawGames = decoded['games'];
    if (baseUrl is! String || !baseUrl.startsWith('https://') || rawGames is! Map) return null;
    final games = <String, S2ArmPsoCatalogEntry>{};
    for (final entry in rawGames.entries) {
      final key = normalizeGid(entry.key.toString());
      if (key == null) continue;
      final parsed = S2ArmPsoCatalogEntry.fromJson(key, entry.value);
      if (parsed != null) games[key] = parsed;
    }
    if (games.isEmpty) return null;
    return _PsoCatalogIndex(
      commit: source is Map && source['commit'] is String ? source['commit'] as String : '',
      baseUrl: baseUrl,
      upstreamFallbackUrl: fallback is String ? fallback : '',
      games: games,
    );
  }

  static Future<_PsoCatalogIndex?> _readIndex() async {
    _PsoCatalogIndex? bundled;
    try {
      bundled = _parseIndex(await loadIndexAsset());
    } catch (error) {
      LoggerService.instance.w('S2Arm PSO catalog: failed to load bundled index: $error');
    }
    try {
      final file = await cachedIndexFile();
      if (await file.exists()) {
        final len = await file.length();
        if (len > 0 && len <= maxIndexBytes) {
          final cached = _parseIndex(await file.readAsString());
          if (cached != null) {
            final markerFile = File('${file.path}.bundled');
            final savedBundled = await markerFile.exists() ? (await markerFile.readAsString()).trim() : '';
            final bundledChanged = bundled != null && savedBundled.isNotEmpty && savedBundled != bundled.commit;
            if (!bundledChanged && (bundled == null || cached.games.length >= bundled.games.length)) {
              return cached;
            }
          }
        }
      }
    } catch (error) {
      LoggerService.instance.w('S2Arm PSO catalog: cached index ignored: $error');
    }
    return bundled;
  }

  /// Active commit and game count of the S2Arm PSO catalog index.
  static Future<({String commit, int count})?> currentIndexSummary() async {
    final index = await _loadIndex();
    if (index == null || index.commit.isEmpty) return null;
    return (commit: index.commit, count: index.games.length);
  }

  /// Validates and atomically caches an updated S2Arm PSO catalog index payload.
  static Future<bool> applyPublishedIndex(Uint8List bytes) async {
    if (bytes.isEmpty || bytes.length > maxIndexBytes) {
      throw const FormatException('S2Arm PSO index size out of range');
    }
    final parsed = _parseIndex(utf8.decode(bytes));
    if (parsed == null || parsed.commit.isEmpty) {
      throw const FormatException('Invalid S2Arm PSO index');
    }
    final current = await _loadIndex();
    if (current != null && current.commit == parsed.commit && current.games.length == parsed.games.length) {
      return false;
    }
    String bundledCommit = '';
    try {
      bundledCommit = _parseIndex(await loadIndexAsset())?.commit ?? '';
    } catch (_) {}
    final file = await cachedIndexFile();
    await file.parent.create(recursive: true);
    if (bundledCommit.isNotEmpty) {
      final marker = File('${file.path}.bundled');
      final markerTmp = File('${marker.path}.partial');
      await markerTmp.writeAsString(bundledCommit, flush: true);
      await markerTmp.rename(marker.path);
    }
    final tmp = File('${file.path}.partial');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(file.path);
    _indexFuture = Future<_PsoCatalogIndex?>.value(parsed);
    return true;
  }

  static Future<S2ArmPsoCatalogEntry?> entryFor(String gid) async {
    final norm = normalizeGid(gid);
    if (norm == null) return null;
    final index = await _loadIndex();
    return index?.games[norm];
  }

  static Future<String?> cachedCatalogPathForGame(
    String gid, {
    Duration timeout = const Duration(milliseconds: 500),
  }) async {
    final norm = normalizeGid(gid);
    if (norm == null) return null;
    try {
      return await _readCachedCatalogPath(norm).timeout(timeout, onTimeout: () => null);
    } catch (error) {
      LoggerService.instance.w('S2Arm PSO catalog: local cache check failed for $norm: $error');
      return null;
    }
  }

  static Future<String?> _readCachedCatalogPath(String gid) async {
    final root = await catalogRootDirectory();
    final tsv = File(path.join(root.path, gid, 'nxnative_pso.tsv'));
    if (await tsv.exists() && await tsv.length() > 0) {
      return tsv.path;
    }
    return null;
  }

  /// Ensures `Library/S2Arm/Catalog/<GID>/nxnative_pso.tsv` is present and up-to-date.
  /// Returns the cached TSV path, or null when offline/cancelled and no prior copy exists or the
  /// title has no catalog entry. Never throws.
  static Future<String?> ensureCatalogForGame(
    String gid, {
    Duration timeout = const Duration(seconds: 6),
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) {
    final norm = normalizeGid(gid);
    if (norm == null || isCancelled?.call() == true) return Future<String?>.value(null);
    final overallTimeout = timeout * 2 + const Duration(seconds: 15);
    final existing = _inflight[norm];
    if (existing != null) {
      return existing;
    }
    Future<String?> run() => _ensureCatalog(
          norm,
          timeout,
          onProgress: onProgress,
          isCancelled: isCancelled,
        ).timeout(
          overallTimeout,
          onTimeout: () {
            LoggerService.instance.w('S2Arm PSO catalog: overall timeout for $norm');
            return null;
          },
        );
    if (isCancelled != null) {
      return run();
    }
    return _inflight[norm] ??= run().whenComplete(() => _inflight.remove(norm));
  }

  static Future<String?> _ensureCatalog(
    String gid,
    Duration timeout, {
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    try {
      if (isCancelled?.call() == true) return null;
      final root = await catalogRootDirectory();
      final dir = Directory(path.join(root.path, gid));
      final tsv = File(path.join(dir.path, 'nxnative_pso.tsv'));
      final metaFile = File(path.join(dir.path, 'meta.json'));

      final index = await _loadIndex();
      final entry = index?.games[gid];
      if (entry == null) return null;

      if (await _isCurrentCache(tsv, metaFile, entry.gzSha256)) {
        LoggerService.instance.i(
          'S2Arm PSO catalog: cache hit for $gid (${entry.compatRows} recipes, ${entry.uniqueStages} stages)',
        );
        return tsv.path;
      }
      if (isCancelled?.call() == true) return null;

      final urls = <String>[
        '${index!.baseUrl.replaceAll(RegExp(r'/+$'), '')}/${entry.file}',
        if (index.upstreamFallbackUrl.isNotEmpty)
          '${index.upstreamFallbackUrl.replaceAll(RegExp(r'/+$'), '')}/${entry.file}',
      ];

      for (final rawUrl in urls) {
        if (isCancelled?.call() == true) return null;
        try {
          final uri = Uri.parse(rawUrl);
          final Uint8List gz;
          if (httpGet == _defaultHttpGet && (onProgress != null || isCancelled != null)) {
            gz = await _downloadWithProgress(
              uri,
              timeout,
              onProgress: (r, t) => onProgress?.call(r, t > 0 ? t : entry.gzBytes),
              isCancelled: isCancelled,
            );
          } else {
            onProgress?.call(0, entry.gzBytes);
            gz = await httpGet(uri, timeout);
            onProgress?.call(gz.length, entry.gzBytes);
          }
          if (isCancelled?.call() == true) return null;
          final decoded = await compute(_verifyAndDecodeCatalog, <String, Object?>{
            'gz': gz,
            'expectedSha': entry.gzSha256,
            'maxExpandedBytes': maxExpandedBytes,
          });
          if (isCancelled?.call() == true) return null;
          await dir.create(recursive: true);
          final tmp = File(path.join(dir.path, 'nxnative_pso.tsv.tmp'));
          await tmp.writeAsBytes(decoded, flush: true);
          if (await tsv.exists()) await tsv.delete();
          await tmp.rename(tsv.path);
          await metaFile.writeAsString(
            jsonEncode(<String, Object?>{
              'gid': gid,
              'gzSha256': entry.gzSha256,
              'commit': index.commit,
              'compatRows': entry.compatRows,
              'uniqueStages': entry.uniqueStages,
            }),
            flush: true,
          );
          LoggerService.instance.i('S2Arm PSO catalog: cached $gid (${entry.compatRows} recipes, ${entry.uniqueStages} stages)');
          return tsv.path;
        } on _CatalogCancelled {
          LoggerService.instance.i('S2Arm PSO catalog: download cancelled for $gid');
          return null;
        } catch (error) {
          LoggerService.instance.w('S2Arm PSO catalog: fetch failed for $gid ($rawUrl): $error');
        }
      }

      // Offline resilience: reuse any previously materialized catalog even if an index update could not be fetched.
      try {
        if (await tsv.exists() && await tsv.length() > 0) {
          return tsv.path;
        }
      } catch (_) {}
      return null;
    } catch (error) {
      LoggerService.instance.w('S2Arm PSO catalog: unexpected error for $gid: $error');
      return null;
    }
  }

  static Future<bool> _isCurrentCache(File tsv, File metaFile, String expectedSha) async {
    try {
      if (!await tsv.exists() || await tsv.length() <= 0) return false;
      if (!await metaFile.exists()) return false;
      final meta = jsonDecode(await metaFile.readAsString());
      return meta is Map && meta['gzSha256'] == expectedSha;
    } catch (_) {
      return false;
    }
  }
}

class _CatalogCancelled implements Exception {
  const _CatalogCancelled();
}

Uint8List _verifyAndDecodeCatalog(Map<String, Object?> payload) {
  final gz = payload['gz']! as Uint8List;
  final expectedSha = payload['expectedSha']! as String;
  final maxExpanded = payload['maxExpandedBytes']! as int;
  final digest = sha256.convert(gz).toString();
  if (digest != expectedSha) {
    throw FormatException('SHA-256 mismatch ($digest != $expectedSha)');
  }
  final decoded = gzip.decode(gz);
  if (decoded.isEmpty || decoded.length > maxExpanded) {
    throw FormatException('Unexpected expanded catalog size: ${decoded.length}');
  }
  return Uint8List.fromList(decoded);
}
