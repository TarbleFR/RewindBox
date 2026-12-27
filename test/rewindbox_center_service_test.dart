import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:external_folder_access/external_folder_access.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/app_signing_info_service.dart';
import 'package:neostation/services/rewindbox_center_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory sandbox;
  late Directory docsDir;
  late Directory supportDir;
  late Directory userDataDir;
  late Directory tmpDir;
  late Directory cloudDir;

  Future<void> writeFile(Directory root, String rel, String content) async {
    final file = File(p.join(root.path, rel.replaceAll('/', Platform.pathSeparator)));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  Future<String> readFile(Directory root, String rel) async {
    final file = File(p.join(root.path, rel.replaceAll('/', Platform.pathSeparator)));
    return file.readAsString();
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sandbox = await Directory.systemTemp.createTemp('rewindbox_center_test_');
    docsDir = await Directory(p.join(sandbox.path, 'docs')).create();
    supportDir = await Directory(p.join(sandbox.path, 'support')).create();
    userDataDir = await Directory(p.join(sandbox.path, 'userData')).create();
    tmpDir = await Directory(p.join(sandbox.path, 'tmp')).create();
    cloudDir = await Directory(p.join(sandbox.path, 'cloud')).create();

    RewindBoxCenterService.debugIsIosOverride = false;
    RewindBoxCenterService.autoSyncDelay = Duration.zero;
    RewindBoxCenterService.documentsDirectory = () async => docsDir;
    RewindBoxCenterService.supportDirectory = () async => supportDir;
    RewindBoxCenterService.userDataDirectoryPath = () async => userDataDir.path;
    RewindBoxCenterService.temporaryRootDirectory = () async => tmpDir;
  });

  tearDown(() async {
    RewindBoxCenterService.debugIsIosOverride = null;
    RewindBoxCenterService.autoSyncDelay = const Duration(milliseconds: 1500);
    if (await sandbox.exists()) {
      await sandbox.delete(recursive: true);
    }
  });

  test('creates browsable console ZIP backup, excludes secrets, and cleans legacy .rbbackup', () async {
    // Included files
    await writeFile(supportDir, 'NeoStation/Dolphin/User/GC/USA/Card A/zelda.gci', 'gc-save');
    await writeFile(supportDir, 'NeoStation/RPCS3/Data/dev_hdd0/home/00000001/savedata/BLES01807/PARAM.SFO', 'ps3-save');
    await writeFile(docsDir, 'Libretro/Saves/Azahar/Azahar/sdmc/Nintendo 3DS/title/00040000/main.sav', '3ds-save');
    await writeFile(docsDir, 'MeloNX/bis/user/save/0000000000000001/slot0', 'switch-save');
    await writeFile(docsDir, 'Libretro/Saves/Beetle PSX HW/Crash.mcr', 'ps1-save');
    await writeFile(userDataDir, 'config.json', '{"theme":"default"}');

    // Excluded sensitive/HD-texture/private-pairing files
    await writeFile(docsDir, 'ARMSX2/inis/secrets.ini', 'SECRET=1');
    await writeFile(docsDir, 'Libretro/Saves/Azahar/Azahar/sysdata/aes_keys.txt', 'KEYS');
    await writeFile(docsDir, 'Libretro/Saves/Beetle PSX HW/Crash-texture-replacements/tex.png', 'PNG');
    await writeFile(supportDir, 'StikJIT/pairing.mobiledevicepairing', 'PRIVATE_PAIRING_KEY');

    // Pre-existing legacy .rbbackup file that must be removed after creating .zip
    final legacyFile = File(p.join(cloudDir.path, RewindBoxCenterService.legacyBackupFileName));
    await legacyFile.writeAsString('legacy');

    await RewindBoxCenterService.linkDirectoryPath(cloudDir.path);
    final result = await RewindBoxCenterService.createOrUpdateBackup();

    expect(result.replacedPrevious, isTrue);

    final zipFile = File(p.join(cloudDir.path, RewindBoxCenterService.backupFileName));
    final metaFile = File(p.join(cloudDir.path, RewindBoxCenterService.backupMetaFileName));
    expect(await zipFile.exists(), isTrue);
    expect(await metaFile.exists(), isTrue);
    expect(await legacyFile.exists(), isFalse);

    final input = InputFileStream(zipFile.path);
    try {
      final archive = ZipDecoder().decodeStream(input);
      final names = archive.files.map((f) => f.name).toSet();

      expect(names, contains('manifest.json'));
      expect(names, contains('Saves/GameCube & Wii (Dolphin)/GC/USA/Card A/zelda.gci'));
      expect(names, contains('Saves/PlayStation 3 (RPCS3)/BLES01807/PARAM.SFO'));
      expect(names, contains('Saves/Nintendo 3DS (Azahar)/sdmc/Nintendo 3DS/title/00040000/main.sav'));
      expect(names, contains('Saves/Nintendo Switch (MeloNX)/save/0000000000000001/slot0'));
      expect(names, contains('Saves/PlayStation 1 (Beetle)/Crash.mcr'));
      expect(names, contains('Configuration/RewindBox/config.json'));
      expect(names, contains('Configuration/RewindBox/shared_preferences.json'));

      // Verify sensitive/excluded files never enter the ZIP
      expect(names.any((n) => n.contains('secrets.ini')), isFalse);
      expect(names.any((n) => n.contains('aes_keys.txt')), isFalse);
      expect(names.any((n) => n.contains('texture-replacements')), isFalse);
      expect(names.any((n) => n.contains('pairing.mobiledevicepairing')), isFalse);
    } finally {
      input.closeSync();
    }

    // Mutate local save and restore via sibling .meta.json
    await writeFile(supportDir, 'NeoStation/Dolphin/User/GC/USA/Card A/zelda.gci', 'corrupted');
    final restoreResult = await RewindBoxCenterService.restoreFromLocalFile(
      archivePath: metaFile.path,
      categories: const <BackupCategory>{BackupCategory.saves},
    );
    expect(restoreResult.restoredSaves, greaterThanOrEqualTo(1));
    expect(await readFile(supportDir, 'NeoStation/Dolphin/User/GC/USA/Card A/zelda.gci'), 'gc-save');
  });

  test('inspectCloudBackup and restoreFromCloud remain backwards-compatible with legacy .rbbackup', () async {
    const payload = 'legacy-ps1-memcard';
    final payloadBytes = utf8.encode(payload);
    final payloadSha = sha256.convert(payloadBytes).toString();
    final legacyPath = p.join(cloudDir.path, RewindBoxCenterService.legacyBackupFileName);

    final encoder = ZipFileEncoder();
    encoder.create(legacyPath, level: DeflateLevel.bestSpeed);
    encoder.addArchiveFile(ArchiveFile.bytes('files/documents/Libretro/Saves/Beetle PSX HW/Legacy.mcr', payloadBytes));
    encoder.addArchiveFile(
      ArchiveFile.bytes(
        'manifest.json',
        utf8.encode(jsonEncode({
          'schemaVersion': RewindBoxCenterService.schemaVersion,
          'createdAtUtc': '2026-12-24T01:00:00Z',
          'appVersion': '0.0.12 (971)',
          'totalBytes': payloadBytes.length,
          'fileCount': 1,
          'savesCount': 1,
          'savestatesCount': 0,
          'configCount': 0,
          'engines': ['libretro_and_metal'],
          'entries': [
            {
              'rootId': 'documents',
              'relativePath': 'Libretro/Saves/Beetle PSX HW/Legacy.mcr',
              'archivePath': 'files/documents/Libretro/Saves/Beetle PSX HW/Legacy.mcr',
              'category': 'saves',
              'engine': 'libretro_and_metal',
              'size': payloadBytes.length,
              'sha256': payloadSha,
            },
          ],
        })),
      ),
    );
    await encoder.close();

    await RewindBoxCenterService.linkDirectoryPath(cloudDir.path);
    final summary = await RewindBoxCenterService.inspectCloudBackup();
    expect(summary, isNotNull);
    expect(summary!.savesCount, 1);

    final restored = await RewindBoxCenterService.restoreFromCloud(
      categories: const <BackupCategory>{BackupCategory.saves},
    );
    expect(restored.restoredSaves, 1);
    expect(await readFile(docsDir, 'Libretro/Saves/Beetle PSX HW/Legacy.mcr'), payload);
  });

  group('AppSigningInfoService', () {
    final now = DateTime.utc(2026, 12, 27, 12, 0, 0);

    AppSigningInfo infoAt(DateTime expiration, {DateTime? created, String? team}) =>
        AppSigningInfo.fromMap({
          'status': 'ok',
          'effectiveExpirationUtc': expiration.toIso8601String(),
          'profileExpirationUtc': expiration.toIso8601String(),
          if (created != null) 'creationUtc': created.toIso8601String(),
          if (team != null) 'teamName': team,
        });

    test('healthy when 6 days remain', () {
      final status = AppSigningInfoService.evaluate(
        infoAt(
          now.add(const Duration(days: 6, hours: 2)),
          created: now.subtract(const Duration(hours: 22)),
          team: 'Personal Team',
        ),
        nowUtc: now,
      );
      expect(status.hasExpiration, isTrue);
      expect(status.urgency, AppSigningUrgency.healthy);
      expect(status.remainingDays, 6);
      expect(status.remainingHours, isNull);
      expect(status.teamName, 'Personal Team');
    });

    test('warning with 1 day when 36 hours remain', () {
      final status = AppSigningInfoService.evaluate(
        infoAt(now.add(const Duration(hours: 36))),
        nowUtc: now,
      );
      expect(status.urgency, AppSigningUrgency.warning);
      expect(status.remainingDays, 1);
      expect(status.remainingHours, isNull);
    });

    test('warning with 14 hours when 14 hours remain', () {
      final status = AppSigningInfoService.evaluate(
        infoAt(now.add(const Duration(hours: 14))),
        nowUtc: now,
      );
      expect(status.urgency, AppSigningUrgency.warning);
      expect(status.remainingDays, isNull);
      expect(status.remainingHours, 14);
    });

    test('critical when 6 hours remain', () {
      final status = AppSigningInfoService.evaluate(
        infoAt(now.add(const Duration(hours: 6))),
        nowUtc: now,
      );
      expect(status.urgency, AppSigningUrgency.critical);
      expect(status.remainingDays, isNull);
      expect(status.remainingHours, 6);
    });

    test('critical with 0 hours when 25 minutes remain', () {
      final status = AppSigningInfoService.evaluate(
        infoAt(now.add(const Duration(minutes: 25))),
        nowUtc: now,
      );
      expect(status.urgency, AppSigningUrgency.critical);
      expect(status.remainingDays, isNull);
      expect(status.remainingHours, 0);
    });

    test('expired when expiration is in the past', () {
      final status = AppSigningInfoService.evaluate(
        infoAt(now.subtract(const Duration(minutes: 5))),
        nowUtc: now,
      );
      expect(status.urgency, AppSigningUrgency.expired);
      expect(status.remainingDays, isNull);
      expect(status.remainingHours, isNull);
    });

    test('unavailable when profile is missing', () {
      final info = AppSigningInfo.fromMap({'status': 'missing'});
      final status = AppSigningInfoService.evaluate(info, nowUtc: now);
      expect(status.hasExpiration, isFalse);
      expect(status.urgency, AppSigningUrgency.unavailable);
    });
  });
}
