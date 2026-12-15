import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/s2arm_pso_catalog_service.dart';
import 'package:path/path.dart' as path;

void main() {
  late Directory tempDir;

  setUp(() async {
    S2ArmPsoCatalogService.resetForTesting();
    tempDir = await Directory.systemTemp.createTemp('s2arm_catalog_test_');
    S2ArmPsoCatalogService.catalogRootDirectory = () async => tempDir;
  });

  tearDown(() async {
    S2ArmPsoCatalogService.resetForTesting();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  String makeIndexJson({
    required String gid,
    required String shaHex,
    required int gzBytes,
    required int rawBytes,
  }) {
    return jsonEncode(<String, Object?>{
      'schema': 1,
      'source': <String, Object?>{
        'repo': 'seedds/nxnative',
        'license': 'MIT',
        'commit': '8e92abc30c206c247c2d53b14e30a29cea13e8fa',
      },
      'baseUrl': 'https://primary.example/games',
      'upstreamFallbackUrl': 'https://fallback.example/dm/games',
      'games': <String, Object?>{
        gid: <String, Object?>{
          'file': '$gid/pso_manifest.tsv.gz',
          'gzSha256': shaHex,
          'gzBytes': gzBytes,
          'rawBytes': rawBytes,
          'compatRows': 1,
          'uniqueStages': 1,
        },
      },
    });
  }

  test('normalizeGid accepts lowercase Switch 2 IDs and rejects non-0400 IDs', () {
    expect(S2ArmPsoCatalogService.normalizeGid('04007ef01f8ae000'), '04007EF01F8AE000');
    expect(S2ArmPsoCatalogService.normalizeGid('01007EF01F8AE000'), isNull);
    expect(S2ArmPsoCatalogService.normalizeGid('invalid'), isNull);
  });

  test('downloads, SHA-256 verifies, decompresses, and reuses cached catalog without extra HTTP', () async {
    const gid = '04007EF01F8AE000';
    final tsvBytes = utf8.encode('# seedds/nxnative\nC\t0123456789abcdef_b\n');
    final gzBytes = Uint8List.fromList(gzip.encode(tsvBytes));
    final digest = sha256.convert(gzBytes).toString();

    S2ArmPsoCatalogService.loadIndexAsset = () async => makeIndexJson(
          gid: gid,
          shaHex: digest,
          gzBytes: gzBytes.length,
          rawBytes: tsvBytes.length,
        );

    var fetches = 0;
    S2ArmPsoCatalogService.httpGet = (uri, timeout) async {
      fetches += 1;
      expect(uri.toString(), 'https://primary.example/games/$gid/pso_manifest.tsv.gz');
      return gzBytes;
    };

    final p1 = await S2ArmPsoCatalogService.ensureCatalogForGame(gid);
    expect(p1, isNotNull);
    expect(fetches, 1);
    expect(File(p1!).readAsBytesSync(), tsvBytes);

    // Second call uses local cache without touching network.
    final p2 = await S2ArmPsoCatalogService.ensureCatalogForGame(gid);
    expect(p2, p1);
    expect(fetches, 1);
  });

  test('rejects corrupted primary SHA-256 and falls back to upstream URL', () async {
    const gid = '0400C3F00006E000';
    final tsvBytes = utf8.encode('# mkW\nC\tabcdef0123456789_b\n');
    final gzBytes = Uint8List.fromList(gzip.encode(tsvBytes));
    final digest = sha256.convert(gzBytes).toString();

    S2ArmPsoCatalogService.loadIndexAsset = () async => makeIndexJson(
          gid: gid,
          shaHex: digest,
          gzBytes: gzBytes.length,
          rawBytes: tsvBytes.length,
        );

    final seenUrls = <String>[];
    S2ArmPsoCatalogService.httpGet = (uri, timeout) async {
      seenUrls.add(uri.toString());
      if (uri.host == 'primary.example') {
        return Uint8List.fromList(gzip.encode(utf8.encode('tampered')));
      }
      return gzBytes;
    };

    final cachedPath = await S2ArmPsoCatalogService.ensureCatalogForGame(gid);
    expect(cachedPath, isNotNull);
    expect(seenUrls, <String>[
      'https://primary.example/games/$gid/pso_manifest.tsv.gz',
      'https://fallback.example/dm/games/$gid/pso_manifest.tsv.gz',
    ]);
    expect(File(cachedPath!).readAsBytesSync(), tsvBytes);
  });

  test('offline resilience reuses previously materialized file even when remote fails', () async {
    const gid = '0400486024DEC000';
    final oldDir = Directory(path.join(tempDir.path, gid))..createSync(recursive: true);
    final oldTsv = File(path.join(oldDir.path, 'nxnative_pso.tsv'))
      ..writeAsStringSync('# cached prior copy\nC\t1111222233334444_b\n');
    File(path.join(oldDir.path, 'meta.json')).writeAsStringSync(jsonEncode(<String, Object?>{
      'gid': gid,
      'gzSha256': '0' * 64,
    }));

    S2ArmPsoCatalogService.loadIndexAsset = () async => makeIndexJson(
          gid: gid,
          shaHex: 'f' * 64,
          gzBytes: 64,
          rawBytes: 128,
        );
    S2ArmPsoCatalogService.httpGet = (uri, timeout) async {
      throw const SocketException('offline');
    };

    final reused = await S2ArmPsoCatalogService.ensureCatalogForGame(gid);
    expect(reused, oldTsv.path);

    // Unknown game or cold offline cache returns null cleanly without throwing.
    expect(await S2ArmPsoCatalogService.ensureCatalogForGame('0400000000000000'), isNull);
  });

  test('cachedCatalogPathForGame returns local path without network or asset index access', () async {
    const gid = '04007EF01F8AE000';
    var indexLoads = 0;
    var fetches = 0;
    S2ArmPsoCatalogService.loadIndexAsset = () async {
      indexLoads += 1;
      throw StateError('loadIndexAsset should not be called');
    };
    S2ArmPsoCatalogService.httpGet = (uri, timeout) async {
      fetches += 1;
      throw StateError('httpGet should not be called');
    };

    // Uncached / invalid IDs return null immediately.
    expect(await S2ArmPsoCatalogService.cachedCatalogPathForGame(gid), isNull);
    expect(await S2ArmPsoCatalogService.cachedCatalogPathForGame('invalid'), isNull);

    // Cached TSV returns immediately without loading index or hitting HTTP.
    final cachedDir = Directory(path.join(tempDir.path, gid))..createSync(recursive: true);
    final cachedTsv = File(path.join(cachedDir.path, 'nxnative_pso.tsv'))
      ..writeAsStringSync('# cached\nC\t0123456789abcdef_b\n');
    expect(await S2ArmPsoCatalogService.cachedCatalogPathForGame(gid.toLowerCase()), cachedTsv.path);
    expect(indexLoads, 0);
    expect(fetches, 0);

    // Failures in catalogRootDirectory never throw out of cachedCatalogPathForGame.
    S2ArmPsoCatalogService.catalogRootDirectory = () async => throw const FileSystemException('boom');
    expect(await S2ArmPsoCatalogService.cachedCatalogPathForGame(gid), isNull);
  });

  test('ensureCatalogForGame forwards byte progress and stops cleanly when isCancelled is true', () async {
    const gid = '04007EF01F8AE000';
    final tsvBytes = utf8.encode('# seedds/nxnative\nC\t0123456789abcdef_b\n');
    final gzBytes = Uint8List.fromList(gzip.encode(tsvBytes));
    final digest = sha256.convert(gzBytes).toString();

    S2ArmPsoCatalogService.loadIndexAsset = () async => makeIndexJson(
          gid: gid,
          shaHex: digest,
          gzBytes: gzBytes.length,
          rawBytes: tsvBytes.length,
        );

    var fetches = 0;
    S2ArmPsoCatalogService.httpGet = (uri, timeout) async {
      fetches += 1;
      return gzBytes;
    };

    final cancelled = await S2ArmPsoCatalogService.ensureCatalogForGame(
      gid,
      isCancelled: () => true,
    );
    expect(cancelled, isNull);
    expect(fetches, 0);

    final progressEvents = <(int, int)>[];
    final downloaded = await S2ArmPsoCatalogService.ensureCatalogForGame(
      gid,
      isCancelled: () => false,
      onProgress: (r, t) => progressEvents.add((r, t)),
    );
    expect(downloaded, isNotNull);
    expect(fetches, 1);
    expect(progressEvents, contains((gzBytes.length, gzBytes.length)));
  });
}
