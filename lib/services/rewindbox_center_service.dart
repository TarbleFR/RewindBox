import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:external_folder_access/external_folder_access.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/datasources/sqlite_service.dart';
import 'config_service.dart';
import 'ios_library_root_relocation.dart';
import 'logger_service.dart';
import 'rewindbox_google_drive_service.dart';

/// Hint describing which cloud destination the user selected.
enum CloudProviderHint { icloud, googleDrive, files }

/// Transport backing the single replacing RewindBox Center backup.
enum CloudDestinationMode { none, filesFolder, googleDrive }

/// Logical data groups managed by RewindBox Center.
enum BackupCategory { saves, savestates, config }

/// Phases emitted during backup creation, inspection, or restoration.
enum RewindBoxCenterPhase {
  scanning,
  archiving,
  uploading,
  downloading,
  verifying,
  restoring,
}

/// Progress snapshot reported to the RewindBox Center UI.
class RewindBoxCenterProgress {
  const RewindBoxCenterProgress({
    required this.phase,
    required this.completed,
    required this.total,
    this.detail = '',
  });

  final RewindBoxCenterPhase phase;
  final int completed;
  final int total;
  final String detail;

  double? get fraction =>
      total > 0 ? (completed / total).clamp(0.0, 1.0) : null;
}

/// Typed exception surfaced to RewindBox Center UI with a stable [code].
class RewindBoxCenterException implements Exception {
  const RewindBoxCenterException(this.code, [this.detail = '']);

  final String code;
  final String detail;

  @override
  String toString() => detail.isEmpty
      ? 'RewindBoxCenterException($code)'
      : 'RewindBoxCenterException($code: $detail)';
}

/// Persistent preferences for RewindBox Center.
class RewindBoxCenterSettings {
  const RewindBoxCenterSettings({
    this.destinationMode = CloudDestinationMode.none,
    this.providerHint = CloudProviderHint.icloud,
    this.folderDisplayName = '',
    this.linkedFolderPath = '',
    this.googleAccountEmail = '',
    this.keepLocalAndCloud = false,
    this.includeSaves = true,
    this.includeSavestates = true,
    this.includeConfig = true,
    this.lastBackupUtc,
    this.lastBackupBytes = 0,
    this.lastSyncUtc,
    this.lastSyncError,
  });

  final CloudDestinationMode destinationMode;
  final CloudProviderHint providerHint;
  final String folderDisplayName;
  final String linkedFolderPath;
  final String googleAccountEmail;
  final bool keepLocalAndCloud;
  final bool includeSaves;
  final bool includeSavestates;
  final bool includeConfig;
  final String? lastBackupUtc;
  final int lastBackupBytes;
  final String? lastSyncUtc;
  final String? lastSyncError;

  bool get isGoogleDrive =>
      destinationMode == CloudDestinationMode.googleDrive;

  bool get hasLinkedFolder {
    if (destinationMode == CloudDestinationMode.googleDrive) {
      return googleAccountEmail.isNotEmpty || folderDisplayName.isNotEmpty;
    }
    if (destinationMode == CloudDestinationMode.filesFolder) {
      return linkedFolderPath.isNotEmpty || folderDisplayName.isNotEmpty;
    }
    return false;
  }

  bool get hasAnyCategorySelected =>
      includeSaves || includeSavestates || includeConfig;

  RewindBoxCenterSettings copyWith({
    CloudDestinationMode? destinationMode,
    CloudProviderHint? providerHint,
    String? folderDisplayName,
    String? linkedFolderPath,
    String? googleAccountEmail,
    bool? keepLocalAndCloud,
    bool? includeSaves,
    bool? includeSavestates,
    bool? includeConfig,
    String? lastBackupUtc,
    bool clearLastBackupUtc = false,
    int? lastBackupBytes,
    String? lastSyncUtc,
    bool clearLastSyncUtc = false,
    String? lastSyncError,
    bool clearLastSyncError = false,
  }) {
    return RewindBoxCenterSettings(
      destinationMode: destinationMode ?? this.destinationMode,
      providerHint: providerHint ?? this.providerHint,
      folderDisplayName: folderDisplayName ?? this.folderDisplayName,
      linkedFolderPath: linkedFolderPath ?? this.linkedFolderPath,
      googleAccountEmail: googleAccountEmail ?? this.googleAccountEmail,
      keepLocalAndCloud: keepLocalAndCloud ?? this.keepLocalAndCloud,
      includeSaves: includeSaves ?? this.includeSaves,
      includeSavestates: includeSavestates ?? this.includeSavestates,
      includeConfig: includeConfig ?? this.includeConfig,
      lastBackupUtc:
          clearLastBackupUtc ? null : (lastBackupUtc ?? this.lastBackupUtc),
      lastBackupBytes: lastBackupBytes ?? this.lastBackupBytes,
      lastSyncUtc: clearLastSyncUtc ? null : (lastSyncUtc ?? this.lastSyncUtc),
      lastSyncError:
          clearLastSyncError ? null : (lastSyncError ?? this.lastSyncError),
    );
  }
}

/// Metadata summary of a RewindBox Center backup archive.
class RewindBoxBackupSummary {
  const RewindBoxBackupSummary({
    required this.createdAtUtc,
    required this.appVersion,
    required this.totalBytes,
    required this.fileCount,
    required this.savesCount,
    required this.savestatesCount,
    required this.configCount,
    required this.engines,
    required this.isDownloaded,
    required this.archiveSizeBytes,
    this.sourceLabel = '',
  });

  final String createdAtUtc;
  final String appVersion;
  final int totalBytes;
  final int fileCount;
  final int savesCount;
  final int savestatesCount;
  final int configCount;
  final List<String> engines;
  final bool isDownloaded;
  final int archiveSizeBytes;
  final String sourceLabel;

  bool get hasSaves => savesCount > 0;
  bool get hasSavestates => savestatesCount > 0;
  bool get hasConfig => configCount > 0;

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': RewindBoxCenterService.schemaVersion,
    'createdAtUtc': createdAtUtc,
    'appVersion': appVersion,
    'totalBytes': totalBytes,
    'fileCount': fileCount,
    'savesCount': savesCount,
    'savestatesCount': savestatesCount,
    'configCount': configCount,
    'engines': engines,
    'archiveSizeBytes': archiveSizeBytes,
  };

  factory RewindBoxBackupSummary.fromJson(
    Map<String, dynamic> json, {
    bool isDownloaded = true,
    int? archiveSizeBytes,
    String sourceLabel = '',
  }) {
    final enginesRaw = json['engines'];
    final engines = enginesRaw is List
        ? enginesRaw.map((e) => e.toString()).where((e) => e.isNotEmpty).toList()
        : <String>[];
    return RewindBoxBackupSummary(
      createdAtUtc: json['createdAtUtc']?.toString() ?? '',
      appVersion: json['appVersion']?.toString() ?? '',
      totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
      fileCount: (json['fileCount'] as num?)?.toInt() ?? 0,
      savesCount: (json['savesCount'] as num?)?.toInt() ?? 0,
      savestatesCount: (json['savestatesCount'] as num?)?.toInt() ?? 0,
      configCount: (json['configCount'] as num?)?.toInt() ?? 0,
      engines: engines,
      isDownloaded: isDownloaded,
      archiveSizeBytes:
          archiveSizeBytes ?? (json['archiveSizeBytes'] as num?)?.toInt() ?? 0,
      sourceLabel: sourceLabel,
    );
  }
}

/// Outcome of creating or replacing the single Cloud backup.
class RewindBoxBackupResult {
  const RewindBoxBackupResult({
    required this.summary,
    required this.bytesWritten,
    required this.replacedPrevious,
  });

  final RewindBoxBackupSummary summary;
  final int bytesWritten;
  final bool replacedPrevious;
}

/// Outcome of restoring a RewindBox Center backup.
class RewindBoxRestoreResult {
  const RewindBoxRestoreResult({
    required this.restoredFiles,
    required this.restoredSaves,
    required this.restoredSavestates,
    required this.restoredConfigFiles,
    required this.restoredPrefsKeys,
    required this.restoredDatabase,
    required this.preRestoreBackupPath,
  });

  final int restoredFiles;
  final int restoredSaves;
  final int restoredSavestates;
  final int restoredConfigFiles;
  final int restoredPrefsKeys;
  final bool restoredDatabase;
  final String preRestoreBackupPath;
}

class _BackupSourceSpec {
  const _BackupSourceSpec({
    required this.rootId,
    required this.relativePath,
    required this.category,
    required this.engine,
    this.isDirectory = true,
    this.excludedChildNames = const <String>{},
    this.excludedExtensions = const <String>{},
  });

  /// One of `documents`, `support`, or `userData`.
  final String rootId;
  final String relativePath;
  final BackupCategory category;
  final String engine;
  final bool isDirectory;
  final Set<String> excludedChildNames;
  final Set<String> excludedExtensions;
}

class _CollectedEntry {
  const _CollectedEntry({
    required this.file,
    required this.rootId,
    required this.relativePath,
    required this.archivePath,
    required this.category,
    required this.engine,
    required this.sizeBytes,
  });

  final File file;
  final String rootId;
  final String relativePath;
  final String archivePath;
  final BackupCategory category;
  final String engine;
  final int sizeBytes;
}

/// Central backup and restore service for RewindBox saves, save states, and
/// configuration, targeting an iCloud Drive or Google Drive folder linked via
/// the iOS Files picker (security-scoped bookmark).
///
/// NOTE: Deliberately does NOT import `lib/services/storage/` so it preserves
/// the storage isolation contract enforced by `test/storage_contract_test.py`.
abstract final class RewindBoxCenterService {
  static final _log = LoggerService.instance;

  static const String bookmarkKey = 'rewindbox_center';
  static const String backupFileName = 'RewindBox-Backup.zip';
  static const String legacyBackupFileName = 'RewindBox-Backup.rbbackup';
  static const String backupMetaFileName = 'RewindBox-Backup.meta.json';
  static const String _manifestFileName = 'manifest.json';
  static const String _prefsArchivePath =
      'Configuration/RewindBox/shared_preferences.json';
  static const String _dbArchivePath = 'Configuration/RewindBox/data.sqlite';
  static const int schemaVersion = 1;

  @visibleForTesting
  static Duration autoSyncDelay = const Duration(milliseconds: 1500);

  static const String _prefPrefix = 'rewindbox_center.';
  static const String _prefDestinationMode = '${_prefPrefix}destination_mode';
  static const String _prefProvider = '${_prefPrefix}provider';
  static const String _prefFolderName = '${_prefPrefix}folder_name';
  static const String _prefFolderPath = '${_prefPrefix}folder_path';
  static const String _prefGoogleEmail = '${_prefPrefix}google_email';
  static const String _prefKeepLocalAndCloud =
      '${_prefPrefix}keep_local_and_cloud';
  static const String _prefIncludeSaves = '${_prefPrefix}include_saves';
  static const String _prefIncludeSavestates =
      '${_prefPrefix}include_savestates';
  static const String _prefIncludeConfig = '${_prefPrefix}include_config';
  static const String _prefLastBackupUtc = '${_prefPrefix}last_backup_utc';
  static const String _prefLastBackupBytes = '${_prefPrefix}last_backup_bytes';
  static const String _prefLastSyncUtc = '${_prefPrefix}last_sync_utc';
  static const String _prefLastSyncError = '${_prefPrefix}last_sync_error';

  static Future<Directory> Function() documentsDirectory =
      getApplicationDocumentsDirectory;
  static Future<Directory> Function() supportDirectory =
      getApplicationSupportDirectory;
  static Future<String> Function() userDataDirectoryPath =
      ConfigService.getUserDataPath;
  static Future<Directory> Function() temporaryRootDirectory = () async {
    final docs = await documentsDirectory();
    return Directory(p.join(p.dirname(p.normalize(docs.path)), 'tmp'));
  };

  @visibleForTesting
  static bool? debugIsIosOverride;
  static bool get _isIos => debugIsIosOverride ?? Platform.isIOS;

  static Future<void>? _inFlightOperation;
  static bool get isBusy => _inFlightOperation != null;
  static int _workDirSequence = 0;

  static const List<String> _sensitivePrefSubstrings = <String>[
    'token',
    'password',
    'secret',
    'auth_key',
    'credential',
    'pairing',
    'retroachievements_token',
    'ra_token',
    'api_key',
    'screenscraper',
  ];

  static const List<String> _localOnlyPrefPrefixes = <String>[
    _prefPrefix,
    'external_folder_access',
    'custom_user_data_path',
  ];

  static const List<_BackupSourceSpec> _sources = <_BackupSourceSpec>[
    // Saves (all embedded engines)
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'Libretro/Saves',
      category: BackupCategory.saves,
      engine: 'libretro_and_metal',
      excludedChildNames: <String>{'Backups', '.staging'},
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/Dolphin/User/GC',
      category: BackupCategory.saves,
      engine: 'dolphin',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/Dolphin/User/Wii/title/00010000',
      category: BackupCategory.saves,
      engine: 'dolphin',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/Dolphin/User/Wii/title/00010004',
      category: BackupCategory.saves,
      engine: 'dolphin',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/Dolphin/User/Wii/shared2/menu/FaceLib/RFL_DB.dat',
      category: BackupCategory.saves,
      engine: 'dolphin',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/Dolphin/Saves',
      category: BackupCategory.saves,
      engine: 'dolphin',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'ARMSX2/Saves',
      category: BackupCategory.saves,
      engine: 'armsx2',
      excludedChildNames: <String>{'Savestates'},
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'ARMSX2/memcards',
      category: BackupCategory.saves,
      engine: 'armsx2',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/RPCS3/Data/dev_hdd0/home/00000001/savedata',
      category: BackupCategory.saves,
      engine: 'rpcs3',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'MeloNX/bis/user/save',
      category: BackupCategory.saves,
      engine: 'melonx',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'MeloNX/bis/user/saveMeta',
      category: BackupCategory.saves,
      engine: 'melonx',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'MeloNX/system/Profiles.json',
      category: BackupCategory.saves,
      engine: 'melonx',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'S2Arm/Saves',
      category: BackupCategory.saves,
      engine: 's2arm',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'XeniOS/Content',
      category: BackupCategory.saves,
      engine: 'xenios',
      excludedChildNames: <String>{'0000000000000000'},
    ),

    // Save states
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'Libretro/States',
      category: BackupCategory.savestates,
      engine: 'libretro_and_metal',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/Dolphin/User/StateSaves',
      category: BackupCategory.savestates,
      engine: 'dolphin',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'ARMSX2/Saves/Savestates',
      category: BackupCategory.savestates,
      engine: 'armsx2',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'ARMSX2/sstates',
      category: BackupCategory.savestates,
      engine: 'armsx2',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/RPCS3/Data/savestates',
      category: BackupCategory.savestates,
      engine: 'rpcs3',
    ),

    // Engine & frontend configuration files (ROMs, BIOS, keys, firmware, secrets, caches, logs excluded)
    _BackupSourceSpec(
      rootId: 'userData',
      relativePath: 'config.json',
      category: BackupCategory.config,
      engine: 'rewindbox',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'RewindTranslation/settings.json',
      category: BackupCategory.config,
      engine: 'rewindbox',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'RewindTranslation/profiles.json',
      category: BackupCategory.config,
      engine: 'rewindbox',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'Libretro/Config',
      category: BackupCategory.config,
      engine: 'libretro_and_metal',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'Libretro/Cheats',
      category: BackupCategory.config,
      engine: 'libretro_and_metal',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'Libretro/Saves/Azahar/Azahar/cheats',
      category: BackupCategory.config,
      engine: 'libretro_and_metal',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'Libretro/SkinFavorites.json',
      category: BackupCategory.config,
      engine: 'libretro_and_metal',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'Libretro/frontend-settings.json',
      category: BackupCategory.config,
      engine: 'libretro_and_metal',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/Dolphin/User/Config',
      category: BackupCategory.config,
      engine: 'dolphin',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/Dolphin/User/GameSettings',
      category: BackupCategory.config,
      engine: 'dolphin',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/Dolphin/User/Profiles',
      category: BackupCategory.config,
      engine: 'dolphin',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/Dolphin/User/Wii/shared2/sys/SYSCONF',
      category: BackupCategory.config,
      engine: 'dolphin',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'ARMSX2/Config',
      category: BackupCategory.config,
      engine: 'armsx2',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'ARMSX2/inis',
      category: BackupCategory.config,
      engine: 'armsx2',
      excludedChildNames: <String>{'secrets.ini'},
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'ARMSX2/cheats',
      category: BackupCategory.config,
      engine: 'armsx2',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'ARMSX2/gamesettings',
      category: BackupCategory.config,
      engine: 'armsx2',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'ARMSX2/inputprofiles',
      category: BackupCategory.config,
      engine: 'armsx2',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/RPCS3/Data/config.yml',
      category: BackupCategory.config,
      engine: 'rpcs3',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/RPCS3/Data/games.yml',
      category: BackupCategory.config,
      engine: 'rpcs3',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/RPCS3/Data/custom_configs',
      category: BackupCategory.config,
      engine: 'rpcs3',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/RPCS3/Data/config',
      category: BackupCategory.config,
      engine: 'rpcs3',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/RPCS3/Data/GuiConfigs',
      category: BackupCategory.config,
      engine: 'rpcs3',
    ),
    _BackupSourceSpec(
      rootId: 'support',
      relativePath: 'NeoStation/RPCS3/Data/input_configs',
      category: BackupCategory.config,
      engine: 'rpcs3',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'MeloNX/config.json',
      category: BackupCategory.config,
      engine: 'melonx',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'MeloNX/rewindbox-graphics.json',
      category: BackupCategory.config,
      engine: 'melonx',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'MeloNX/config',
      category: BackupCategory.config,
      engine: 'melonx',
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'S2Arm/rewindbox-game-settings.json',
      category: BackupCategory.config,
      engine: 's2arm',
      isDirectory: false,
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'XeniOS/Engine',
      category: BackupCategory.config,
      engine: 'xenios',
      excludedChildNames: <String>{'logs', 'xenia.log', 'last-fatal.txt'},
      excludedExtensions: <String>{'.log'},
    ),
    _BackupSourceSpec(
      rootId: 'documents',
      relativePath: 'XeniOS/Frontend',
      category: BackupCategory.config,
      engine: 'xenios',
    ),
  ];

  // ---------------------------------------------------------------------------
  // Settings & folder bookmark
  // ---------------------------------------------------------------------------

  static CloudProviderHint _parseProvider(String? raw) {
    return switch (raw) {
      'googleDrive' => CloudProviderHint.googleDrive,
      'files' => CloudProviderHint.files,
      _ => CloudProviderHint.icloud,
    };
  }

  static CloudProviderHint detectProviderHint(
    String folderPath, {
    CloudProviderHint preferred = CloudProviderHint.icloud,
  }) {
    final lower = folderPath.toLowerCase();
    if (lower.contains('google') && lower.contains('drive')) {
      return CloudProviderHint.googleDrive;
    }
    if (lower.contains('mobile documents') || lower.contains('icloud')) {
      return CloudProviderHint.icloud;
    }
    return preferred;
  }

  static String _displayNameForPath(String folderPath) {
    final base = p.basename(p.normalize(folderPath));
    return base.isEmpty ? folderPath : base;
  }

  static CloudDestinationMode _parseDestinationMode(
    String? raw, {
    required String folderName,
    required String folderPath,
  }) {
    switch (raw) {
      case 'googleDrive':
        return CloudDestinationMode.googleDrive;
      case 'filesFolder':
        return CloudDestinationMode.filesFolder;
      case 'none':
        return CloudDestinationMode.none;
      default:
        // Backwards compatibility with settings written before Google Drive OAuth.
        return (folderPath.isNotEmpty || folderName.isNotEmpty)
            ? CloudDestinationMode.filesFolder
            : CloudDestinationMode.none;
    }
  }

  static Future<RewindBoxCenterSettings> loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final folderName = prefs.getString(_prefFolderName) ?? '';
    final folderPath = prefs.getString(_prefFolderPath) ?? '';
    final mode = _parseDestinationMode(
      prefs.getString(_prefDestinationMode),
      folderName: folderName,
      folderPath: folderPath,
    );
    return RewindBoxCenterSettings(
      destinationMode: mode,
      providerHint: _parseProvider(prefs.getString(_prefProvider)),
      folderDisplayName: folderName,
      linkedFolderPath: folderPath,
      googleAccountEmail: prefs.getString(_prefGoogleEmail) ?? '',
      keepLocalAndCloud: prefs.getBool(_prefKeepLocalAndCloud) ?? false,
      includeSaves: prefs.getBool(_prefIncludeSaves) ?? true,
      includeSavestates: prefs.getBool(_prefIncludeSavestates) ?? true,
      includeConfig: prefs.getBool(_prefIncludeConfig) ?? true,
      lastBackupUtc: prefs.getString(_prefLastBackupUtc),
      lastBackupBytes: prefs.getInt(_prefLastBackupBytes) ?? 0,
      lastSyncUtc: prefs.getString(_prefLastSyncUtc),
      lastSyncError: prefs.getString(_prefLastSyncError),
    );
  }

  static Future<void> saveSettings(RewindBoxCenterSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefDestinationMode, settings.destinationMode.name);
    await prefs.setString(_prefProvider, settings.providerHint.name);
    await prefs.setString(_prefFolderName, settings.folderDisplayName);
    await prefs.setString(_prefFolderPath, settings.linkedFolderPath);
    await prefs.setString(_prefGoogleEmail, settings.googleAccountEmail);
    await prefs.setBool(_prefKeepLocalAndCloud, settings.keepLocalAndCloud);
    await prefs.setBool(_prefIncludeSaves, settings.includeSaves);
    await prefs.setBool(_prefIncludeSavestates, settings.includeSavestates);
    await prefs.setBool(_prefIncludeConfig, settings.includeConfig);
    if (settings.lastBackupUtc != null && settings.lastBackupUtc!.isNotEmpty) {
      await prefs.setString(_prefLastBackupUtc, settings.lastBackupUtc!);
    } else {
      await prefs.remove(_prefLastBackupUtc);
    }
    await prefs.setInt(_prefLastBackupBytes, settings.lastBackupBytes);
    if (settings.lastSyncUtc != null && settings.lastSyncUtc!.isNotEmpty) {
      await prefs.setString(_prefLastSyncUtc, settings.lastSyncUtc!);
    } else {
      await prefs.remove(_prefLastSyncUtc);
    }
    if (settings.lastSyncError != null && settings.lastSyncError!.isNotEmpty) {
      await prefs.setString(_prefLastSyncError, settings.lastSyncError!);
    } else {
      await prefs.remove(_prefLastSyncError);
    }
  }

  /// Opens the native iOS Files folder picker so the user selects their
  /// iCloud Drive (or compatible Files) folder once and RewindBox retains a
  /// security-scoped bookmark across relaunches.
  static Future<RewindBoxCenterSettings?> pickCloudFolder({
    required CloudProviderHint preferredProvider,
  }) async {
    final picked = await ExternalFolderAccess.pickAndActivateFolder(
      key: bookmarkKey,
    );
    if (picked == null || picked.isEmpty) return null;
    await RewindBoxGoogleDriveService.signOut();
    final current = await loadSettings();
    final updated = current.copyWith(
      destinationMode: CloudDestinationMode.filesFolder,
      providerHint: detectProviderHint(picked, preferred: preferredProvider),
      folderDisplayName: _displayNameForPath(picked),
      linkedFolderPath: picked,
      googleAccountEmail: '',
      clearLastSyncError: true,
    );
    await saveSettings(updated);
    return updated;
  }

  /// Connects RewindBox Center directly to Google Drive (`drive.file` scope)
  /// via OAuth 2.0 PKCE in `ASWebAuthenticationSession`.
  /// Returns `null` when the user cancels sign-in.
  static Future<RewindBoxCenterSettings?> connectGoogleDrive({
    String? customClientId,
  }) async {
    try {
      final account = await RewindBoxGoogleDriveService.signIn(
        customClientId: customClientId,
      );
      if (account == null) return null;
      await ExternalFolderAccess.clearBookmark(key: bookmarkKey);
      final current = await loadSettings();
      final updated = current.copyWith(
        destinationMode: CloudDestinationMode.googleDrive,
        providerHint: CloudProviderHint.googleDrive,
        folderDisplayName: RewindBoxGoogleDriveService.backupFolderName,
        linkedFolderPath: '',
        googleAccountEmail: account.email,
        clearLastSyncError: true,
      );
      await saveSettings(updated);
      return updated;
    } on GoogleDriveException catch (error) {
      throw _mapGoogleDriveException(error);
    }
  }

  /// Explicitly links a local/cloud directory (useful outside iOS or in tests).
  static Future<RewindBoxCenterSettings> linkDirectoryPath(
    String directoryPath, {
    CloudProviderHint preferredProvider = CloudProviderHint.files,
  }) async {
    await RewindBoxGoogleDriveService.signOut();
    final current = await loadSettings();
    final updated = current.copyWith(
      destinationMode: CloudDestinationMode.filesFolder,
      providerHint: detectProviderHint(
        directoryPath,
        preferred: preferredProvider,
      ),
      folderDisplayName: _displayNameForPath(directoryPath),
      linkedFolderPath: directoryPath,
      googleAccountEmail: '',
      clearLastSyncError: true,
    );
    await saveSettings(updated);
    return updated;
  }

  static Future<RewindBoxCenterSettings> unlinkCloudFolder() async {
    await ExternalFolderAccess.clearBookmark(key: bookmarkKey);
    await RewindBoxGoogleDriveService.signOut();
    final current = await loadSettings();
    final updated = current.copyWith(
      destinationMode: CloudDestinationMode.none,
      folderDisplayName: '',
      linkedFolderPath: '',
      googleAccountEmail: '',
      keepLocalAndCloud: false,
      clearLastSyncError: true,
    );
    await saveSettings(updated);
    return updated;
  }

  static RewindBoxCenterException _mapGoogleDriveException(
    GoogleDriveException error,
  ) {
    switch (error.code) {
      case 'clientIdMissing':
        return RewindBoxCenterException('googleClientIdMissing', error.detail);
      case 'invalidClientId':
        return RewindBoxCenterException('googleClientIdInvalid', error.detail);
      case 'accessLost':
        return RewindBoxCenterException('accessLost', error.detail);
      case 'backupMissing':
        return RewindBoxCenterException('backupMissing', error.detail);
      default:
        return RewindBoxCenterException('googleDriveError', error.detail);
    }
  }

  static Future<RewindBoxCenterSettings> setKeepLocalAndCloud(
    bool enabled,
  ) async {
    final current = await loadSettings();
    final updated = current.copyWith(
      keepLocalAndCloud: enabled && current.hasLinkedFolder,
      clearLastSyncError: enabled,
    );
    await saveSettings(updated);
    return updated;
  }

  static Future<RewindBoxCenterSettings> setIncludedCategories({
    bool? includeSaves,
    bool? includeSavestates,
    bool? includeConfig,
  }) async {
    final current = await loadSettings();
    final updated = current.copyWith(
      includeSaves: includeSaves,
      includeSavestates: includeSavestates,
      includeConfig: includeConfig,
    );
    await saveSettings(updated);
    return updated;
  }

  // ---------------------------------------------------------------------------
  // Paths & filtering
  // ---------------------------------------------------------------------------

  static Future<Map<String, String>> _resolveRoots() async {
    final docs = p.normalize((await documentsDirectory()).path);
    final support = p.normalize((await supportDirectory()).path);
    final userData = p.normalize(await userDataDirectoryPath());
    return <String, String>{
      'documents': docs,
      'support': support,
      'userData': userData,
    };
  }

  static Future<Directory> _createOperationWorkDir(String tag) async {
    final tmp = await temporaryRootDirectory();
    final dir = Directory(
      p.join(
        tmp.path,
        'rewindbox-center',
        'op-$tag-${DateTime.now().microsecondsSinceEpoch}-${++_workDirSequence}',
      ),
    );
    await dir.create(recursive: true);
    return dir;
  }

  static Future<void> _cleanupDirectory(Directory dir) async {
    if (await dir.exists()) {
      try {
        await dir.delete(recursive: true);
      } catch (error) {
        _log.w('RewindBox Center cleanup skipped: $error');
      }
    }
  }

  static bool _shouldSkipName(String name) {
    if (name.isEmpty || name == '.DS_Store') return true;
    if (name.startsWith('.') && name.endsWith('.icloud')) return true;
    return false;
  }

  static bool _isSafeRelativePath(String raw) {
    if (raw.isEmpty ||
        raw.startsWith('/') ||
        raw.contains('\\') ||
        raw.contains('\x00')) {
      return false;
    }
    final parts = raw.split('/');
    for (final part in parts) {
      if (part.isEmpty || part == '.' || part == '..') return false;
    }
    return true;
  }

  static bool _isSensitivePrefKey(String key) {
    final lower = key.toLowerCase();
    for (final prefix in _localOnlyPrefPrefixes) {
      if (lower.startsWith(prefix.toLowerCase())) return true;
    }
    for (final token in _sensitivePrefSubstrings) {
      if (lower.contains(token)) return true;
    }
    return false;
  }

  static Future<Map<String, Object?>> _exportFilteredPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    final out = <String, Object?>{};
    final keys = prefs.getKeys().toList()..sort();
    for (final key in keys) {
      if (_isSensitivePrefKey(key)) continue;
      final value = prefs.get(key);
      if (value is String ||
          value is bool ||
          value is int ||
          value is double ||
          value is List<String>) {
        out[key] = value;
      }
    }
    return out;
  }

  static Future<int> _importFilteredPreferences(
    Map<String, dynamic> payload,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    var restored = 0;
    for (final entry in payload.entries) {
      final key = entry.key;
      if (_isSensitivePrefKey(key)) continue;
      final value = entry.value;
      if (value is bool) {
        await prefs.setBool(key, value);
        restored++;
      } else if (value is int) {
        await prefs.setInt(key, value);
        restored++;
      } else if (value is double) {
        await prefs.setDouble(key, value);
        restored++;
      } else if (value is String) {
        await prefs.setString(key, value);
        restored++;
      } else if (value is List) {
        final strings = value.map((e) => e.toString()).toList();
        await prefs.setStringList(key, strings);
        restored++;
      }
    }
    return restored;
  }

  static const Set<String> _azaharExcludedTopDirs = <String>{
    'sysdata',
    'nand',
    'load',
    'shaders',
    'cache',
    'log',
    'states',
    'cheats',
  };

  static const Set<String> _azaharExcludedTitleHighIds = <String>{
    '0004000e',
    '0004008c',
    '00040010',
    '00040030',
    '0004009b',
    '00040130',
    '00040138',
  };

  static bool _shouldSkipCollectedSubpath(
    _BackupSourceSpec spec,
    List<String> subParts,
  ) {
    if (subParts.isEmpty) return true;
    if (subParts.any(_shouldSkipName)) return true;
    if (spec.excludedChildNames.contains(subParts.first)) return true;

    if (spec.excludedExtensions.isNotEmpty) {
      final lowerExt = p.extension(subParts.last).toLowerCase();
      if (spec.excludedExtensions.contains(lowerExt)) return true;
    }

    if (spec.relativePath == 'Libretro/Saves') {
      // Skip Beetle PSX HW / Metal HD texture packs and dumps.
      for (final part in subParts) {
        final lower = part.toLowerCase();
        if (lower.endsWith('-texture-replacements') ||
            lower.endsWith('-texture-replacements-pages') ||
            lower.endsWith('-texture-dump') ||
            lower.endsWith('-texture-dump-pages')) {
          return true;
        }
      }
      // Skip 3DS staging directories placed next to Azahar/Azahar.
      if (subParts.length >= 2 &&
          subParts[0] == 'Azahar' &&
          subParts[1].startsWith('.neostation-')) {
        return true;
      }
      // Inside Azahar/Azahar: exclude keys, NAND, HD textures, caches, logs,
      // states, cheats (backed up under config), updates, DLC, and installed ROMs.
      if (subParts.length >= 3 &&
          subParts[0] == 'Azahar' &&
          subParts[1] == 'Azahar') {
        final azaharTop = subParts[2];
        if (_azaharExcludedTopDirs.contains(azaharTop.toLowerCase()) ||
            azaharTop.startsWith('.neostation-')) {
          return true;
        }
        if (azaharTop.toLowerCase() == 'sdmc') {
          for (var i = 3; i < subParts.length; i++) {
            final lower = subParts[i].toLowerCase();
            if (lower == 'content') return true;
            if (lower == 'title' && i + 1 < subParts.length) {
              if (_azaharExcludedTitleHighIds.contains(
                subParts[i + 1].toLowerCase(),
              )) {
                return true;
              }
            }
          }
        }
      }
    }

    return false;
  }

  static String _libretroCoreFolderLabel(String coreFolder) =>
      switch (coreFolder) {
        'Azahar' => 'Nintendo 3DS (Azahar)',
        'Beetle PSX HW' => 'PlayStation 1 (Beetle)',
        'DeSmuME' => 'Nintendo DS (DeSmuME)',
        'PPSSPP' => 'PSP (PPSSPP)',
        _ => 'Libretro',
      };

  static String _humanArchivePath(
    _BackupSourceSpec spec,
    String fullRel,
    List<String> subParts,
  ) {
    final tail = subParts.join('/');
    switch (spec.relativePath) {
      // Saves
      case 'Libretro/Saves':
        if (subParts.isEmpty) return 'Saves/Libretro';
        final first = subParts.first;
        if (first == 'Azahar') {
          final startIdx =
              subParts.length >= 2 && subParts[1] == 'Azahar' ? 2 : 1;
          final rest = subParts.skip(startIdx).join('/');
          return rest.isEmpty
              ? 'Saves/Nintendo 3DS (Azahar)'
              : 'Saves/Nintendo 3DS (Azahar)/$rest';
        }
        if (first == 'Beetle PSX HW' ||
            first == 'DeSmuME' ||
            first == 'PPSSPP') {
          final rest = subParts.skip(1).join('/');
          final label = _libretroCoreFolderLabel(first);
          return rest.isEmpty ? 'Saves/$label' : 'Saves/$label/$rest';
        }
        return 'Saves/Libretro/$tail';
      case 'NeoStation/Dolphin/User/GC':
        return 'Saves/GameCube & Wii (Dolphin)/GC/$tail';
      case 'NeoStation/Dolphin/User/Wii/title/00010000':
        return 'Saves/GameCube & Wii (Dolphin)/Wii/title/00010000/$tail';
      case 'NeoStation/Dolphin/User/Wii/title/00010004':
        return 'Saves/GameCube & Wii (Dolphin)/Wii/title/00010004/$tail';
      case 'NeoStation/Dolphin/User/Wii/shared2/menu/FaceLib/RFL_DB.dat':
        return 'Saves/GameCube & Wii (Dolphin)/Wii/Mii/RFL_DB.dat';
      case 'NeoStation/Dolphin/Saves':
        return 'Saves/GameCube & Wii (Dolphin)/Saves/$tail';
      case 'ARMSX2/Saves':
        return 'Saves/PlayStation 2 (ARMSX2)/Saves/$tail';
      case 'ARMSX2/memcards':
        return 'Saves/PlayStation 2 (ARMSX2)/MemoryCards/$tail';
      case 'NeoStation/RPCS3/Data/dev_hdd0/home/00000001/savedata':
        return 'Saves/PlayStation 3 (RPCS3)/$tail';
      case 'MeloNX/bis/user/save':
        return 'Saves/Nintendo Switch (MeloNX)/save/$tail';
      case 'MeloNX/bis/user/saveMeta':
        return 'Saves/Nintendo Switch (MeloNX)/saveMeta/$tail';
      case 'MeloNX/system/Profiles.json':
        return 'Saves/Nintendo Switch (MeloNX)/Profiles.json';
      case 'S2Arm/Saves':
        return 'Saves/Nintendo Switch 2 (S2Arm)/$tail';
      case 'XeniOS/Content':
        return 'Saves/Xbox 360 (XeniOS)/$tail';

      // Save states
      case 'Libretro/States':
        if (subParts.isEmpty) return 'Savestates/Libretro';
        final first = subParts.first;
        if (first == 'Beetle PSX HW' ||
            first == 'DeSmuME' ||
            first == 'Azahar' ||
            first == 'PPSSPP') {
          final rest = subParts.skip(1).join('/');
          final label = _libretroCoreFolderLabel(first);
          return rest.isEmpty ? 'Savestates/$label' : 'Savestates/$label/$rest';
        }
        return 'Savestates/Libretro/$tail';
      case 'NeoStation/Dolphin/User/StateSaves':
        return 'Savestates/GameCube & Wii (Dolphin)/$tail';
      case 'ARMSX2/Saves/Savestates':
        return 'Savestates/PlayStation 2 (ARMSX2)/Savestates/$tail';
      case 'ARMSX2/sstates':
        return 'Savestates/PlayStation 2 (ARMSX2)/sstates/$tail';
      case 'NeoStation/RPCS3/Data/savestates':
        return 'Savestates/PlayStation 3 (RPCS3)/$tail';

      // Configuration
      case 'config.json':
        if (spec.rootId == 'userData') {
          return 'Configuration/RewindBox/config.json';
        }
        return 'files/${spec.rootId}/$fullRel';
      case 'RewindTranslation/settings.json':
        return 'Configuration/RewindBox/RewindTranslation/settings.json';
      case 'RewindTranslation/profiles.json':
        return 'Configuration/RewindBox/RewindTranslation/profiles.json';
      case 'Libretro/Saves/Azahar/Azahar/cheats':
        return 'Configuration/Nintendo 3DS (Azahar)/cheats/$tail';
      case 'Libretro/Config':
        return 'Configuration/Libretro/Config/$tail';
      case 'Libretro/Cheats':
        return 'Configuration/Libretro/Cheats/$tail';
      case 'Libretro/SkinFavorites.json':
        return 'Configuration/Libretro/SkinFavorites.json';
      case 'Libretro/frontend-settings.json':
        return 'Configuration/Libretro/frontend-settings.json';
      case 'NeoStation/Dolphin/User/Config':
        return 'Configuration/GameCube & Wii (Dolphin)/Config/$tail';
      case 'NeoStation/Dolphin/User/GameSettings':
        return 'Configuration/GameCube & Wii (Dolphin)/GameSettings/$tail';
      case 'NeoStation/Dolphin/User/Profiles':
        return 'Configuration/GameCube & Wii (Dolphin)/Profiles/$tail';
      case 'NeoStation/Dolphin/User/Wii/shared2/sys/SYSCONF':
        return 'Configuration/GameCube & Wii (Dolphin)/Wii/SYSCONF';
      case 'ARMSX2/Config':
        return 'Configuration/PlayStation 2 (ARMSX2)/Config/$tail';
      case 'ARMSX2/inis':
        return 'Configuration/PlayStation 2 (ARMSX2)/inis/$tail';
      case 'ARMSX2/cheats':
        return 'Configuration/PlayStation 2 (ARMSX2)/cheats/$tail';
      case 'ARMSX2/gamesettings':
        return 'Configuration/PlayStation 2 (ARMSX2)/gamesettings/$tail';
      case 'ARMSX2/inputprofiles':
        return 'Configuration/PlayStation 2 (ARMSX2)/inputprofiles/$tail';
      case 'NeoStation/RPCS3/Data/config.yml':
        return 'Configuration/PlayStation 3 (RPCS3)/config.yml';
      case 'NeoStation/RPCS3/Data/games.yml':
        return 'Configuration/PlayStation 3 (RPCS3)/games.yml';
      case 'NeoStation/RPCS3/Data/custom_configs':
        return 'Configuration/PlayStation 3 (RPCS3)/custom_configs/$tail';
      case 'NeoStation/RPCS3/Data/config':
        return 'Configuration/PlayStation 3 (RPCS3)/config/$tail';
      case 'NeoStation/RPCS3/Data/GuiConfigs':
        return 'Configuration/PlayStation 3 (RPCS3)/GuiConfigs/$tail';
      case 'NeoStation/RPCS3/Data/input_configs':
        return 'Configuration/PlayStation 3 (RPCS3)/input_configs/$tail';
      case 'MeloNX/config.json':
        return 'Configuration/Nintendo Switch (MeloNX)/config.json';
      case 'MeloNX/rewindbox-graphics.json':
        return 'Configuration/Nintendo Switch (MeloNX)/rewindbox-graphics.json';
      case 'MeloNX/config':
        return 'Configuration/Nintendo Switch (MeloNX)/config/$tail';
      case 'S2Arm/rewindbox-game-settings.json':
        return 'Configuration/Nintendo Switch 2 (S2Arm)/rewindbox-game-settings.json';
      case 'XeniOS/Engine':
        return 'Configuration/Xbox 360 (XeniOS)/Engine/$tail';
      case 'XeniOS/Frontend':
        return 'Configuration/Xbox 360 (XeniOS)/Frontend/$tail';
      default:
        return 'files/${spec.rootId}/$fullRel';
    }
  }

  static Future<List<_CollectedEntry>> _collectFiles(
    Map<String, String> roots,
    Set<BackupCategory> categories,
  ) async {
    final collected = <_CollectedEntry>[];
    final seenArchivePaths = <String>{};

    for (final spec in _sources) {
      if (!categories.contains(spec.category)) continue;
      final rootPath = roots[spec.rootId];
      if (rootPath == null) continue;
      final absPath = p.join(
        rootPath,
        spec.relativePath.replaceAll('/', Platform.pathSeparator),
      );
      if (!spec.isDirectory) {
        final type = await FileSystemEntity.type(absPath, followLinks: false);
        if (type != FileSystemEntityType.file) continue;
        final file = File(absPath);
        final length = await file.length();
        final rel = spec.relativePath;
        final candidate = _humanArchivePath(spec, rel, const <String>[]);
        final archivePath = seenArchivePaths.contains(candidate)
            ? 'files/${spec.rootId}/$rel'
            : candidate;
        if (seenArchivePaths.add(archivePath)) {
          collected.add(
            _CollectedEntry(
              file: file,
              rootId: spec.rootId,
              relativePath: rel,
              archivePath: archivePath,
              category: spec.category,
              engine: spec.engine,
              sizeBytes: length,
            ),
          );
        }
        continue;
      }

      final dir = Directory(absPath);
      if (!await dir.exists()) continue;

      final entities = <FileSystemEntity>[];
      await for (final entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        entities.add(entity);
      }
      entities.sort((a, b) => a.path.compareTo(b.path));

      for (final entity in entities) {
        if (entity is! File) continue;
        final entityType = await FileSystemEntity.type(
          entity.path,
          followLinks: false,
        );
        if (entityType != FileSystemEntityType.file) continue;

        final subRel = p.relative(entity.path, from: absPath);
        final subParts = p.split(subRel);
        if (_shouldSkipCollectedSubpath(spec, subParts)) continue;

        final fullRel = p
            .join(spec.relativePath, subRel)
            .split(Platform.pathSeparator)
            .join('/');
        if (!_isSafeRelativePath(fullRel)) continue;
        final candidate = _humanArchivePath(spec, fullRel, subParts);
        final archivePath = seenArchivePaths.contains(candidate)
            ? 'files/${spec.rootId}/$fullRel'
            : candidate;
        if (!seenArchivePaths.add(archivePath)) continue;

        final length = await entity.length();
        collected.add(
          _CollectedEntry(
            file: entity,
            rootId: spec.rootId,
            relativePath: fullRel,
            archivePath: archivePath,
            category: spec.category,
            engine: spec.engine,
            sizeBytes: length,
          ),
        );
      }
    }

    return collected;
  }

  static Future<File?> _snapshotDatabase(
    String userDataPath,
    Directory workDir,
  ) async {
    final dbPath = p.join(userDataPath, 'data.sqlite');
    final dbFile = File(dbPath);
    if (!await dbFile.exists()) return null;

    final outFile = File(p.join(workDir.path, 'data.sqlite.snapshot'));
    if (await outFile.exists()) await outFile.delete();

    try {
      final adapter = await SqliteService.instance.database;
      final escaped = outFile.path.replaceAll("'", "''");
      adapter.rawDb.execute("VACUUM INTO '$escaped';");
      if (await outFile.exists() && await outFile.length() > 0) {
        return outFile;
      }
    } catch (error) {
      _log.w(
        'RewindBox Center: VACUUM INTO unavailable, falling back to direct copy: $error',
      );
    }

    try {
      await dbFile.copy(outFile.path);
      return outFile;
    } catch (error, stack) {
      _log.e(
        'RewindBox Center: failed snapshotting data.sqlite',
        error: error,
        stackTrace: stack,
      );
      return null;
    }
  }

  static Future<String> _readAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (info.buildNumber.isNotEmpty) {
        return '${info.version} (${info.buildNumber})';
      }
      return info.version;
    } catch (_) {
      return 'unknown';
    }
  }

  static Future<T> _runExclusive<T>(Future<T> Function() action) async {
    final previous = _inFlightOperation;
    if (previous != null) {
      throw const RewindBoxCenterException(
        'busy',
        'Another backup or restore operation is already running.',
      );
    }
    final completer = Completer<void>();
    _inFlightOperation = completer.future;
    try {
      return await action();
    } finally {
      _inFlightOperation = null;
      completer.complete();
    }
  }

  // ---------------------------------------------------------------------------
  // Create / replace single Cloud backup & manual export
  // ---------------------------------------------------------------------------

  static Future<String> _resolveLocalArchivePath(String selectedPath) async {
    if (selectedPath.toLowerCase().endsWith('.json')) {
      final parent = p.dirname(selectedPath);
      for (final name in const <String>[backupFileName, legacyBackupFileName]) {
        final candidate = p.join(parent, name);
        if (await File(candidate).exists()) return candidate;
      }
    }
    return selectedPath;
  }

  static Future<
    ({
      int archiveSize,
      int totalBytes,
      int fileCount,
      int savesCount,
      int savestatesCount,
      int configCount,
      List<String> engines,
    })
  > _encodeBackupArchiveInIsolate({
    required List<Map<String, Object>> entries,
    required String? dbSnapshotPath,
    required Uint8List? prefsJsonBytes,
    required String outputArchivePath,
    required String createdAtUtc,
    required String appVersion,
    required int schemaVersion,
    required String manifestFileName,
    required String dbArchivePath,
    required String prefsArchivePath,
  }) async {
    final outFile = File(outputArchivePath);
    if (await outFile.exists()) await outFile.delete();
    final encoder = ZipFileEncoder();
    encoder.create(outputArchivePath, level: DeflateLevel.bestSpeed);
    var encoderOpen = true;

    final manifestEntries = <Map<String, Object?>>[];
    final engines = <String>{};
    var savesCount = 0;
    var savestatesCount = 0;
    var configCount = 0;
    var totalBytes = 0;

    try {
      for (final item in entries) {
        final filePath = item['filePath'] as String;
        final rootId = item['rootId'] as String;
        final relativePath = item['relativePath'] as String;
        final archivePath = item['archivePath'] as String;
        final categoryName = item['category'] as String;
        final engine = item['engine'] as String;
        final sizeBytes = item['sizeBytes'] as int;

        final file = File(filePath);
        final digest = (await sha256.bind(file.openRead()).first).toString();
        await encoder.addFile(file, archivePath);
        manifestEntries.add(<String, Object?>{
          'rootId': rootId,
          'relativePath': relativePath,
          'archivePath': archivePath,
          'category': categoryName,
          'engine': engine,
          'size': sizeBytes,
          'sha256': digest,
        });
        engines.add(engine);
        totalBytes += sizeBytes;
        if (categoryName == BackupCategory.saves.name) {
          savesCount++;
        } else if (categoryName == BackupCategory.savestates.name) {
          savestatesCount++;
        } else {
          configCount++;
        }
      }

      if (dbSnapshotPath != null) {
        final dbFile = File(dbSnapshotPath);
        final dbBytes = await dbFile.length();
        final dbSha = (await sha256.bind(dbFile.openRead()).first).toString();
        await encoder.addFile(dbFile, dbArchivePath);
        manifestEntries.add(<String, Object?>{
          'rootId': 'userData',
          'relativePath': 'data.sqlite',
          'archivePath': dbArchivePath,
          'category': BackupCategory.config.name,
          'engine': 'rewindbox',
          'size': dbBytes,
          'sha256': dbSha,
          'isDatabase': true,
        });
        engines.add('rewindbox');
        configCount++;
        totalBytes += dbBytes;
      }

      if (prefsJsonBytes != null) {
        final prefsSha = sha256.convert(prefsJsonBytes).toString();
        encoder.addArchiveFile(
          ArchiveFile.bytes(prefsArchivePath, prefsJsonBytes),
        );
        manifestEntries.add(<String, Object?>{
          'rootId': 'prefs',
          'relativePath': 'shared_preferences.json',
          'archivePath': prefsArchivePath,
          'category': BackupCategory.config.name,
          'engine': 'rewindbox',
          'size': prefsJsonBytes.length,
          'sha256': prefsSha,
          'isPreferences': true,
        });
        engines.add('rewindbox');
        configCount++;
        totalBytes += prefsJsonBytes.length;
      }

      final sortedEngines = engines.toList()..sort();
      final manifest = <String, Object?>{
        'schemaVersion': schemaVersion,
        'createdAtUtc': createdAtUtc,
        'appVersion': appVersion,
        'totalBytes': totalBytes,
        'fileCount': manifestEntries.length,
        'savesCount': savesCount,
        'savestatesCount': savestatesCount,
        'configCount': configCount,
        'engines': sortedEngines,
        'entries': manifestEntries,
      };
      encoder.addArchiveFile(
        ArchiveFile.bytes(
          manifestFileName,
          utf8.encode(jsonEncode(manifest)),
        ),
      );

      await encoder.close();
      encoderOpen = false;

      if (!await outFile.exists()) {
        throw const FileSystemException('Generated backup archive is missing.');
      }
      final archiveSize = await outFile.length();
      if (archiveSize == 0) {
        throw const FileSystemException('Generated backup archive is empty.');
      }

      return (
        archiveSize: archiveSize,
        totalBytes: totalBytes,
        fileCount: manifestEntries.length,
        savesCount: savesCount,
        savestatesCount: savestatesCount,
        configCount: configCount,
        engines: sortedEngines,
      );
    } catch (_) {
      if (encoderOpen) {
        try {
          await encoder.close();
        } catch (_) {}
      }
      rethrow;
    }
  }

  static Future<Map<String, Object?>> _readArchiveSummaryInIsolate({
    required String archivePath,
    required String manifestFileName,
    required int expectedSchemaVersion,
  }) async {
    final file = File(archivePath);
    if (!await file.exists()) {
      return <String, Object?>{'ok': false, 'code': 'backupMissing'};
    }
    final size = await file.length();
    InputFileStream? input;
    try {
      input = InputFileStream(archivePath);
      final archive = ZipDecoder().decodeStream(input);
      final manifestFile = archive.findFile(manifestFileName);
      if (manifestFile == null) {
        return <String, Object?>{'ok': false, 'code': 'invalidArchive'};
      }
      final manifestBytes = manifestFile.readBytes();
      if (manifestBytes == null) {
        return <String, Object?>{'ok': false, 'code': 'invalidArchive'};
      }
      final decoded = jsonDecode(utf8.decode(manifestBytes));
      if (decoded is! Map) {
        return <String, Object?>{'ok': false, 'code': 'invalidArchive'};
      }
      final map = Map<String, dynamic>.from(decoded);
      if ((map['schemaVersion'] as num?)?.toInt() != expectedSchemaVersion) {
        return <String, Object?>{'ok': false, 'code': 'unsupportedVersion'};
      }
      return <String, Object?>{
        'ok': true,
        'size': size,
        'manifest': map,
      };
    } on FormatException {
      return <String, Object?>{'ok': false, 'code': 'invalidArchive'};
    } finally {
      input?.closeSync();
    }
  }

  static Future<Map<String, Object?>> _extractAndVerifyArchiveInIsolate({
    required String archivePath,
    required String stageDirPath,
    required Set<String> selectedCategoryNames,
    required String manifestFileName,
    required int expectedSchemaVersion,
  }) async {
    final zipFile = File(archivePath);
    if (!await zipFile.exists()) {
      return <String, Object?>{'ok': false, 'code': 'backupMissing'};
    }
    final stageDir = Directory(stageDirPath);
    await stageDir.create(recursive: true);

    InputFileStream? input;
    final staged = <Map<String, Object?>>[];
    try {
      input = InputFileStream(archivePath);
      final Archive archive;
      final Map<String, dynamic> manifest;
      try {
        archive = ZipDecoder().decodeStream(input);
        final manifestFile = archive.findFile(manifestFileName);
        if (manifestFile == null) {
          return <String, Object?>{'ok': false, 'code': 'invalidArchive'};
        }
        final manifestBytes = manifestFile.readBytes();
        if (manifestBytes == null) {
          return <String, Object?>{'ok': false, 'code': 'invalidArchive'};
        }
        final decoded = jsonDecode(utf8.decode(manifestBytes));
        if (decoded is! Map) {
          return <String, Object?>{'ok': false, 'code': 'invalidArchive'};
        }
        manifest = Map<String, dynamic>.from(decoded);
      } on FormatException {
        return <String, Object?>{'ok': false, 'code': 'invalidArchive'};
      }

      if ((manifest['schemaVersion'] as num?)?.toInt() != expectedSchemaVersion) {
        return <String, Object?>{'ok': false, 'code': 'unsupportedVersion'};
      }
      final rawEntries = manifest['entries'];
      if (rawEntries is! List) {
        return <String, Object?>{'ok': false, 'code': 'invalidArchive'};
      }

      var index = 0;
      for (final raw in rawEntries) {
        if (raw is! Map) {
          return <String, Object?>{'ok': false, 'code': 'invalidArchive'};
        }
        final entry = Map<String, dynamic>.from(raw);
        final catName = entry['category']?.toString() ?? '';
        if (!selectedCategoryNames.contains(catName)) continue;

        final archiveName = entry['archivePath']?.toString() ?? '';
        final expectedSha = entry['sha256']?.toString().toLowerCase() ?? '';
        final rootId = entry['rootId']?.toString() ?? '';
        final relPath = entry['relativePath']?.toString() ?? '';
        final isDb = entry['isDatabase'] == true;
        final isPrefs = entry['isPreferences'] == true;

        final zf = archive.findFile(archiveName);
        if (zf == null) {
          return <String, Object?>{
            'ok': false,
            'code': 'corruptArchive',
            'detail': archiveName,
          };
        }

        final stagedPath = p.join(stageDirPath, 'entry_$index');
        final out = OutputFileStream(stagedPath);
        try {
          zf.writeContent(out);
        } finally {
          out.closeSync();
        }

        final actualSha =
            (await sha256.bind(File(stagedPath).openRead()).first).toString();
        if (expectedSha.isEmpty || actualSha != expectedSha) {
          return <String, Object?>{
            'ok': false,
            'code': 'checksumMismatch',
            'detail': relPath,
          };
        }

        staged.add(<String, Object?>{
          'stagedPath': stagedPath,
          'rootId': rootId,
          'relativePath': relPath,
          'categoryName': catName,
          'isDatabase': isDb,
          'isPreferences': isPrefs,
        });
        index++;
      }

      return <String, Object?>{'ok': true, 'items': staged};
    } finally {
      input?.closeSync();
    }
  }

  static Future<({
    File archiveFile,
    File metaFile,
    RewindBoxBackupSummary summary,
    int archiveSize,
    String createdAtUtc,
    int fileCount,
  })> _buildLocalBackupArchive({
    required Set<BackupCategory> categories,
    required Directory workDir,
    required String sourceLabel,
    void Function(RewindBoxCenterProgress progress)? onProgress,
  }) async {
    final tempArchive = File(p.join(workDir.path, backupFileName));
    final tempMeta = File(p.join(workDir.path, backupMetaFileName));

    onProgress?.call(
      const RewindBoxCenterProgress(
        phase: RewindBoxCenterPhase.scanning,
        completed: 0,
        total: 0,
      ),
    );

    final roots = await _resolveRoots();
    final entries = await _collectFiles(roots, categories);
    final dbSnapshot = categories.contains(BackupCategory.config)
        ? await _snapshotDatabase(roots['userData']!, workDir)
        : null;
    final prefsMap = categories.contains(BackupCategory.config)
        ? await _exportFilteredPreferences()
        : null;

    final totalSteps =
        entries.length +
        (dbSnapshot != null ? 1 : 0) +
        (prefsMap != null ? 1 : 0);
    final createdAtUtc = DateTime.now().toUtc().toIso8601String();
    final appVersion = await _readAppVersion();

    onProgress?.call(
      RewindBoxCenterProgress(
        phase: RewindBoxCenterPhase.archiving,
        completed: 0,
        total: totalSteps,
        detail: backupFileName,
      ),
    );

    final serializedEntries = <Map<String, Object>>[
      for (final entry in entries)
        <String, Object>{
          'filePath': entry.file.path,
          'rootId': entry.rootId,
          'relativePath': entry.relativePath,
          'archivePath': entry.archivePath,
          'category': entry.category.name,
          'engine': entry.engine,
          'sizeBytes': entry.sizeBytes,
        },
    ];
    final prefsJsonBytes = prefsMap != null
        ? Uint8List.fromList(
            utf8.encode(const JsonEncoder.withIndent('  ').convert(prefsMap)),
          )
        : null;
    final dbSnapshotPath = dbSnapshot?.path;
    final outputArchivePath = tempArchive.path;

    final encoded = await Isolate.run(
      () => _encodeBackupArchiveInIsolate(
        entries: serializedEntries,
        dbSnapshotPath: dbSnapshotPath,
        prefsJsonBytes: prefsJsonBytes,
        outputArchivePath: outputArchivePath,
        createdAtUtc: createdAtUtc,
        appVersion: appVersion,
        schemaVersion: schemaVersion,
        manifestFileName: _manifestFileName,
        dbArchivePath: _dbArchivePath,
        prefsArchivePath: _prefsArchivePath,
      ),
    );

    final summary = RewindBoxBackupSummary(
      createdAtUtc: createdAtUtc,
      appVersion: appVersion,
      totalBytes: encoded.totalBytes,
      fileCount: encoded.fileCount,
      savesCount: encoded.savesCount,
      savestatesCount: encoded.savestatesCount,
      configCount: encoded.configCount,
      engines: encoded.engines,
      isDownloaded: true,
      archiveSizeBytes: encoded.archiveSize,
      sourceLabel: sourceLabel,
    );

    await tempMeta.writeAsString(
      const JsonEncoder.withIndent('  ').convert(summary.toJson()),
      flush: true,
    );

    onProgress?.call(
      RewindBoxCenterProgress(
        phase: RewindBoxCenterPhase.archiving,
        completed: totalSteps,
        total: totalSteps,
        detail: backupFileName,
      ),
    );

    return (
      archiveFile: tempArchive,
      metaFile: tempMeta,
      summary: summary,
      archiveSize: encoded.archiveSize,
      createdAtUtc: createdAtUtc,
      fileCount: encoded.fileCount,
    );
  }

  static Future<RewindBoxBackupResult> createOrUpdateBackup({
    bool isAutoSync = false,
    void Function(RewindBoxCenterProgress progress)? onProgress,
  }) {
    return _runExclusive(() async {
      final settings = await loadSettings();
      if (!settings.hasLinkedFolder) {
        throw const RewindBoxCenterException('noFolder');
      }

      final categories = <BackupCategory>{
        if (settings.includeSaves) BackupCategory.saves,
        if (settings.includeSavestates) BackupCategory.savestates,
        if (settings.includeConfig) BackupCategory.config,
      };
      if (categories.isEmpty) {
        throw const RewindBoxCenterException('noCategories');
      }

      final workDir = await _createOperationWorkDir('backup');
      try {
        var replacedPrevious = false;

        if (!settings.isGoogleDrive) {
          if (_isIos) {
            final resolved = await ExternalFolderAccess.resolveBookmarkedFolder(
              key: bookmarkKey,
            );
            if (resolved == null) {
              final reason =
                  ExternalFolderAccess.resolveFailure(key: bookmarkKey)?.message ??
                  'Folder access expired.';
              throw RewindBoxCenterException('accessLost', reason);
            }
          }
          final fallbackDir = settings.linkedFolderPath.isEmpty
              ? null
              : settings.linkedFolderPath;
          final existingInfo = await ExternalFolderAccess.coordinatedInspectFile(
            key: bookmarkKey,
            relativePath: backupFileName,
            fallbackDirectoryPath: fallbackDir,
          );
          final legacyInfo = await ExternalFolderAccess.coordinatedInspectFile(
            key: bookmarkKey,
            relativePath: legacyBackupFileName,
            fallbackDirectoryPath: fallbackDir,
          );
          replacedPrevious = existingInfo.exists || legacyInfo.exists;
        }

        final built = await _buildLocalBackupArchive(
          categories: categories,
          workDir: workDir,
          sourceLabel: settings.folderDisplayName,
          onProgress: onProgress,
        );

        if (settings.isGoogleDrive) {
          onProgress?.call(
            RewindBoxCenterProgress(
              phase: RewindBoxCenterPhase.uploading,
              completed: 0,
              total: built.archiveSize,
              detail: backupFileName,
            ),
          );
          replacedPrevious = await RewindBoxGoogleDriveService.replaceFile(
            fileName: backupFileName,
            sourceFile: built.archiveFile,
            mimeType: 'application/zip',
            onProgress: (sent, total) {
              onProgress?.call(
                RewindBoxCenterProgress(
                  phase: RewindBoxCenterPhase.uploading,
                  completed: sent,
                  total: total,
                  detail: backupFileName,
                ),
              );
            },
          );
          await RewindBoxGoogleDriveService.replaceFile(
            fileName: backupMetaFileName,
            sourceFile: built.metaFile,
            mimeType: 'application/json',
          );
          try {
            final removedLegacy =
                await RewindBoxGoogleDriveService.deleteFile(
                  legacyBackupFileName,
                );
            if (removedLegacy) replacedPrevious = true;
          } catch (error) {
            _log.w(
              'RewindBox Center: legacy Drive backup cleanup skipped: $error',
            );
          }
        } else {
          final fallbackDir = settings.linkedFolderPath.isEmpty
              ? null
              : settings.linkedFolderPath;
          onProgress?.call(
            const RewindBoxCenterProgress(
              phase: RewindBoxCenterPhase.uploading,
              completed: 0,
              total: 2,
              detail: backupFileName,
            ),
          );
          final replacedMain =
              await ExternalFolderAccess.coordinatedReplaceFile(
                key: bookmarkKey,
                relativePath: backupFileName,
                sourcePath: built.archiveFile.path,
                fallbackDirectoryPath: fallbackDir,
              );
          if (!replacedMain) {
            throw const RewindBoxCenterException(
              'uploadFailed',
              'Cloud provider rejected the backup replacement.',
            );
          }
          onProgress?.call(
            const RewindBoxCenterProgress(
              phase: RewindBoxCenterPhase.uploading,
              completed: 1,
              total: 2,
              detail: backupMetaFileName,
            ),
          );
          await ExternalFolderAccess.coordinatedReplaceFile(
            key: bookmarkKey,
            relativePath: backupMetaFileName,
            sourcePath: built.metaFile.path,
            fallbackDirectoryPath: fallbackDir,
          );
          try {
            await ExternalFolderAccess.coordinatedDeleteFile(
              key: bookmarkKey,
              relativePath: legacyBackupFileName,
              fallbackDirectoryPath: fallbackDir,
            );
          } catch (error) {
            _log.w(
              'RewindBox Center: legacy cloud backup cleanup skipped: $error',
            );
          }
        }

        final latest = await loadSettings();
        await saveSettings(
          latest.copyWith(
            lastBackupUtc: built.createdAtUtc,
            lastBackupBytes: built.archiveSize,
            lastSyncUtc: built.createdAtUtc,
            clearLastSyncError: true,
          ),
        );

        _log.i(
          'RewindBox Center: ${isAutoSync ? "auto-sync" : "backup"} complete '
          '(${built.fileCount} files, ${built.archiveSize} bytes, '
          'mode=${settings.destinationMode.name}, replaced=$replacedPrevious).',
        );

        return RewindBoxBackupResult(
          summary: built.summary,
          bytesWritten: built.archiveSize,
          replacedPrevious: replacedPrevious,
        );
      } on RewindBoxCenterException {
        rethrow;
      } on GoogleDriveException catch (error) {
        throw _mapGoogleDriveException(error);
      } on ExternalFolderAccessException catch (error) {
        throw RewindBoxCenterException('accessLost', error.message ?? error.code);
      } catch (error) {
        throw RewindBoxCenterException('backupFailed', error.toString());
      } finally {
        await _cleanupDirectory(workDir);
      }
    });
  }

  /// Builds a verified backup archive and opens iOS's Files export sheet
  /// (`forExporting`), where providers like Google Drive are always enabled.
  /// Returns `null` when the user cancels or outside iOS.
  static Future<RewindBoxBackupResult?> exportBackupToFile({
    void Function(RewindBoxCenterProgress progress)? onProgress,
  }) {
    return _runExclusive(() async {
      final settings = await loadSettings();
      final categories = <BackupCategory>{
        if (settings.includeSaves) BackupCategory.saves,
        if (settings.includeSavestates) BackupCategory.savestates,
        if (settings.includeConfig) BackupCategory.config,
      };
      if (categories.isEmpty) {
        throw const RewindBoxCenterException('noCategories');
      }

      final workDir = await _createOperationWorkDir('export');
      try {
        final built = await _buildLocalBackupArchive(
          categories: categories,
          workDir: workDir,
          sourceLabel: backupFileName,
          onProgress: onProgress,
        );
        final exported = await ExternalFolderAccess.exportFile(
          built.archiveFile.path,
        );
        if (!exported) return null;
        return RewindBoxBackupResult(
          summary: built.summary,
          bytesWritten: built.archiveSize,
          replacedPrevious: false,
        );
      } on RewindBoxCenterException {
        rethrow;
      } on ExternalFolderAccessException catch (error) {
        throw RewindBoxCenterException(
          'backupFailed',
          error.message ?? error.code,
        );
      } catch (error) {
        throw RewindBoxCenterException('backupFailed', error.toString());
      } finally {
        await _cleanupDirectory(workDir);
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Inspect Cloud backup
  // ---------------------------------------------------------------------------

  static Future<RewindBoxBackupSummary?> inspectCloudBackup() async {
    final settings = await loadSettings();
    if (!settings.hasLinkedFolder) return null;

    if (settings.isGoogleDrive) {
      final workDir = await _createOperationWorkDir('inspect');
      try {
        final info =
            await RewindBoxGoogleDriveService.inspectFile(backupFileName) ??
            await RewindBoxGoogleDriveService.inspectFile(legacyBackupFileName);
        if (info == null) return null;
        try {
          final metaFile = File(p.join(workDir.path, 'inspect.meta.json'));
          await RewindBoxGoogleDriveService.downloadFile(
            fileName: backupMetaFileName,
            destinationFile: metaFile,
          );
          final decoded = jsonDecode(
            await metaFile.readAsString(encoding: utf8),
          );
          if (decoded is Map) {
            return RewindBoxBackupSummary.fromJson(
              Map<String, dynamic>.from(decoded),
              isDownloaded: true,
              archiveSizeBytes: info.sizeBytes,
              sourceLabel: RewindBoxGoogleDriveService.backupFolderName,
            );
          }
        } catch (error) {
          _log.w('RewindBox Center: Google Drive meta fallback: $error');
        }
        return RewindBoxBackupSummary(
          createdAtUtc: info.modifiedTime,
          appVersion: '',
          totalBytes: info.sizeBytes,
          fileCount: 0,
          savesCount: 0,
          savestatesCount: 0,
          configCount: 0,
          engines: const <String>[],
          isDownloaded: true,
          archiveSizeBytes: info.sizeBytes,
          sourceLabel: RewindBoxGoogleDriveService.backupFolderName,
        );
      } on GoogleDriveException catch (error) {
        throw _mapGoogleDriveException(error);
      } finally {
        await _cleanupDirectory(workDir);
      }
    }

    if (_isIos) {
      final resolved = await ExternalFolderAccess.resolveBookmarkedFolder(
        key: bookmarkKey,
      );
      if (resolved == null) {
        final reason =
            ExternalFolderAccess.resolveFailure(key: bookmarkKey)?.message ??
            'Folder access expired.';
        throw RewindBoxCenterException('accessLost', reason);
      }
    }

    final fallbackDir = settings.linkedFolderPath.isEmpty
        ? null
        : settings.linkedFolderPath;
    var activeArchiveName = backupFileName;
    var archiveInfo = await ExternalFolderAccess.coordinatedInspectFile(
      key: bookmarkKey,
      relativePath: backupFileName,
      fallbackDirectoryPath: fallbackDir,
    );
    if (!archiveInfo.exists) {
      final legacyInfo = await ExternalFolderAccess.coordinatedInspectFile(
        key: bookmarkKey,
        relativePath: legacyBackupFileName,
        fallbackDirectoryPath: fallbackDir,
      );
      if (!legacyInfo.exists) return null;
      activeArchiveName = legacyBackupFileName;
      archiveInfo = legacyInfo;
    }

    final metaInfo = await ExternalFolderAccess.coordinatedInspectFile(
      key: bookmarkKey,
      relativePath: backupMetaFileName,
      fallbackDirectoryPath: fallbackDir,
    );

    final workDir = await _createOperationWorkDir('inspect');
    try {
      if (metaInfo.exists && metaInfo.isDownloaded) {
        final tempMetaPath = p.join(workDir.path, 'inspect.meta.json');
        await ExternalFolderAccess.coordinatedCopyOutFile(
          key: bookmarkKey,
          relativePath: backupMetaFileName,
          destinationPath: tempMetaPath,
          fallbackDirectoryPath: fallbackDir,
        );
        final decoded = jsonDecode(
          await File(tempMetaPath).readAsString(encoding: utf8),
        );
        if (decoded is Map) {
          return RewindBoxBackupSummary.fromJson(
            Map<String, dynamic>.from(decoded),
            isDownloaded: archiveInfo.isDownloaded,
            archiveSizeBytes: archiveInfo.sizeBytes,
            sourceLabel: settings.folderDisplayName,
          );
        }
      }

      if (archiveInfo.isDownloaded) {
        final tempZip = p.join(workDir.path, activeArchiveName);
        await ExternalFolderAccess.coordinatedCopyOutFile(
          key: bookmarkKey,
          relativePath: activeArchiveName,
          destinationPath: tempZip,
          fallbackDirectoryPath: fallbackDir,
        );
        return await _readSummaryFromArchive(
          tempZip,
          sourceLabel: settings.folderDisplayName,
        );
      }

      return RewindBoxBackupSummary(
        createdAtUtc: archiveInfo.modifiedMs > 0
            ? DateTime.fromMillisecondsSinceEpoch(
                archiveInfo.modifiedMs,
                isUtc: true,
              ).toIso8601String()
            : '',
        appVersion: '',
        totalBytes: archiveInfo.sizeBytes,
        fileCount: 0,
        savesCount: 0,
        savestatesCount: 0,
        configCount: 0,
        engines: const <String>[],
        isDownloaded: false,
        archiveSizeBytes: archiveInfo.sizeBytes,
        sourceLabel: settings.folderDisplayName,
      );
    } catch (error) {
      _log.w('RewindBox Center: inspectCloudBackup fallback: $error');
      return RewindBoxBackupSummary(
        createdAtUtc: archiveInfo.modifiedMs > 0
            ? DateTime.fromMillisecondsSinceEpoch(
                archiveInfo.modifiedMs,
                isUtc: true,
              ).toIso8601String()
            : '',
        appVersion: '',
        totalBytes: archiveInfo.sizeBytes,
        fileCount: 0,
        savesCount: 0,
        savestatesCount: 0,
        configCount: 0,
        engines: const <String>[],
        isDownloaded: archiveInfo.isDownloaded,
        archiveSizeBytes: archiveInfo.sizeBytes,
        sourceLabel: settings.folderDisplayName,
      );
    } finally {
      await _cleanupDirectory(workDir);
    }
  }

  static Future<RewindBoxBackupSummary> inspectLocalArchive(
    String archivePath,
  ) async {
    final resolvedPath = await _resolveLocalArchivePath(archivePath);
    return _readSummaryFromArchive(
      resolvedPath,
      sourceLabel: p.basename(resolvedPath),
    );
  }

  static Future<RewindBoxBackupSummary> _readSummaryFromArchive(
    String archivePath, {
    String sourceLabel = '',
  }) async {
    final result = await Isolate.run(
      () => _readArchiveSummaryInIsolate(
        archivePath: archivePath,
        manifestFileName: _manifestFileName,
        expectedSchemaVersion: schemaVersion,
      ),
    );
    if (result['ok'] != true) {
      throw RewindBoxCenterException(
        result['code']?.toString() ?? 'invalidArchive',
      );
    }
    final size = (result['size'] as num).toInt();
    final map = Map<String, dynamic>.from(result['manifest'] as Map);
    return RewindBoxBackupSummary.fromJson(
      map,
      isDownloaded: true,
      archiveSizeBytes: size,
      sourceLabel: sourceLabel,
    );
  }

  // ---------------------------------------------------------------------------
  // Restore from Cloud or local backup file
  // ---------------------------------------------------------------------------

  static Future<RewindBoxRestoreResult> restoreFromCloud({
    required Set<BackupCategory> categories,
    void Function(RewindBoxCenterProgress progress)? onProgress,
  }) {
    return _runExclusive(() async {
      final settings = await loadSettings();
      if (!settings.hasLinkedFolder) {
        throw const RewindBoxCenterException('noFolder');
      }
      if (categories.isEmpty) {
        throw const RewindBoxCenterException('noCategories');
      }
      if (settings.isGoogleDrive) {
        final workDir = await _createOperationWorkDir('restore-cloud');
        try {
          final existingZip = await RewindBoxGoogleDriveService.inspectFile(
            backupFileName,
          );
          final remoteName = existingZip != null
              ? backupFileName
              : legacyBackupFileName;
          onProgress?.call(
            RewindBoxCenterProgress(
              phase: RewindBoxCenterPhase.downloading,
              completed: 0,
              total: 1,
              detail: remoteName,
            ),
          );
          final localZip = File(p.join(workDir.path, remoteName));
          await RewindBoxGoogleDriveService.downloadFile(
            fileName: remoteName,
            destinationFile: localZip,
            onProgress: (received, total) {
              onProgress?.call(
                RewindBoxCenterProgress(
                  phase: RewindBoxCenterPhase.downloading,
                  completed: received,
                  total: total,
                  detail: remoteName,
                ),
              );
            },
          );
          return await _restoreArchiveFile(
            localZip.path,
            categories: categories,
            workDir: workDir,
            onProgress: onProgress,
          );
        } on RewindBoxCenterException {
          rethrow;
        } on GoogleDriveException catch (error) {
          throw _mapGoogleDriveException(error);
        } catch (error) {
          throw RewindBoxCenterException('restoreFailed', error.toString());
        } finally {
          await _cleanupDirectory(workDir);
        }
      }
      if (_isIos) {
        final resolved = await ExternalFolderAccess.resolveBookmarkedFolder(
          key: bookmarkKey,
        );
        if (resolved == null) {
          final reason =
              ExternalFolderAccess.resolveFailure(key: bookmarkKey)?.message ??
              'Folder access expired.';
          throw RewindBoxCenterException('accessLost', reason);
        }
      }

      final fallbackDir = settings.linkedFolderPath.isEmpty
          ? null
          : settings.linkedFolderPath;
      var activeArchiveName = backupFileName;
      var archiveInfo = await ExternalFolderAccess.coordinatedInspectFile(
        key: bookmarkKey,
        relativePath: backupFileName,
        fallbackDirectoryPath: fallbackDir,
      );
      if (!archiveInfo.exists) {
        final legacyInfo = await ExternalFolderAccess.coordinatedInspectFile(
          key: bookmarkKey,
          relativePath: legacyBackupFileName,
          fallbackDirectoryPath: fallbackDir,
        );
        if (!legacyInfo.exists) {
          throw const RewindBoxCenterException('backupMissing');
        }
        activeArchiveName = legacyBackupFileName;
        archiveInfo = legacyInfo;
      }

      final workDir = await _createOperationWorkDir('restore-cloud');
      try {
        onProgress?.call(
          RewindBoxCenterProgress(
            phase: RewindBoxCenterPhase.downloading,
            completed: 0,
            total: 1,
            detail: activeArchiveName,
          ),
        );
        final localZip = p.join(workDir.path, activeArchiveName);
        await ExternalFolderAccess.coordinatedCopyOutFile(
          key: bookmarkKey,
          relativePath: activeArchiveName,
          destinationPath: localZip,
          fallbackDirectoryPath: fallbackDir,
        );
        return await _restoreArchiveFile(
          localZip,
          categories: categories,
          workDir: workDir,
          onProgress: onProgress,
        );
      } catch (error) {
        if (error is RewindBoxCenterException) rethrow;
        if (error is ExternalFolderAccessException) {
          throw RewindBoxCenterException('accessLost', error.message ?? error.code);
        }
        throw RewindBoxCenterException('restoreFailed', error.toString());
      } finally {
        await _cleanupDirectory(workDir);
      }
    });
  }

  static Future<RewindBoxRestoreResult> restoreFromLocalFile({
    required String archivePath,
    required Set<BackupCategory> categories,
    void Function(RewindBoxCenterProgress progress)? onProgress,
  }) {
    return _runExclusive(() async {
      if (categories.isEmpty) {
        throw const RewindBoxCenterException('noCategories');
      }
      final workDir = await _createOperationWorkDir('restore-local');
      try {
        final resolvedPath = await _resolveLocalArchivePath(archivePath);
        return await _restoreArchiveFile(
          resolvedPath,
          categories: categories,
          workDir: workDir,
          onProgress: onProgress,
        );
      } catch (error) {
        if (error is RewindBoxCenterException) rethrow;
        throw RewindBoxCenterException('restoreFailed', error.toString());
      } finally {
        await _cleanupDirectory(workDir);
      }
    });
  }

  static Future<RewindBoxRestoreResult> _restoreArchiveFile(
    String archivePath, {
    required Set<BackupCategory> categories,
    required Directory workDir,
    void Function(RewindBoxCenterProgress progress)? onProgress,
  }) async {
    final zipFile = File(archivePath);
    if (!await zipFile.exists()) {
      throw const RewindBoxCenterException('backupMissing');
    }

    final roots = await _resolveRoots();
    final stageDirPath = p.join(workDir.path, 'stage');
    final selectedCategoryNames = categories.map((c) => c.name).toSet();

    onProgress?.call(
      const RewindBoxCenterProgress(
        phase: RewindBoxCenterPhase.verifying,
        completed: 0,
        total: 1,
      ),
    );

    final extracted = await Isolate.run(
      () => _extractAndVerifyArchiveInIsolate(
        archivePath: archivePath,
        stageDirPath: stageDirPath,
        selectedCategoryNames: selectedCategoryNames,
        manifestFileName: _manifestFileName,
        expectedSchemaVersion: schemaVersion,
      ),
    );
    if (extracted['ok'] != true) {
      throw RewindBoxCenterException(
        extracted['code']?.toString() ?? 'invalidArchive',
        extracted['detail']?.toString() ?? '',
      );
    }

    final stagedItems = <({
      Map<String, dynamic> meta,
      File stagedFile,
      String targetPath,
    })>[];
    File? stagedDatabase;
    File? stagedPrefs;

    for (final raw in extracted['items'] as List) {
      final item = Map<String, dynamic>.from(raw as Map);
      final stagedFile = File(item['stagedPath'] as String);
      final rootId = item['rootId'] as String;
      final relPath = item['relativePath'] as String;
      final catName = item['categoryName'] as String;
      final isDb = item['isDatabase'] == true;
      final isPrefs = item['isPreferences'] == true;

      if (isPrefs) {
        stagedPrefs = stagedFile;
      } else if (isDb) {
        stagedDatabase = stagedFile;
      } else {
        final rootPath = roots[rootId];
        if (rootPath == null || !_isSafeRelativePath(relPath)) {
          throw RewindBoxCenterException('invalidArchive', relPath);
        }
        final targetPath = p.normalize(
          p.join(rootPath, relPath.replaceAll('/', Platform.pathSeparator)),
        );
        if (!p.isWithin(rootPath, targetPath)) {
          throw RewindBoxCenterException('invalidArchive', relPath);
        }
        stagedItems.add((
          meta: <String, dynamic>{
            'rootId': rootId,
            'relativePath': relPath,
            'category': catName,
          },
          stagedFile: stagedFile,
          targetPath: targetPath,
        ));
      }
    }

    // Phase 2: Save previous local files into a bounded pre-restore safety
    // folder and apply staged files atomically.
    final preRestoreDir = Directory(
      p.join(
        roots['support']!,
        'NeoStation',
        'Maintenance',
        'RewindBoxCenterPreRestore',
      ),
    );
    await _cleanupDirectory(preRestoreDir);
    await preRestoreDir.create(recursive: true);

    var restoredSaves = 0;
    var restoredSavestates = 0;
    var restoredConfigFiles = 0;
    var restoredPrefsKeys = 0;
    var restoredDatabase = false;
    var restoredFiles = 0;

    final applyTotal =
        stagedItems.length +
        (stagedDatabase != null ? 1 : 0) +
        (stagedPrefs != null ? 1 : 0);
    var applyIndex = 0;

    Future<void> backupAndReplace(File staged, File target, String backupRel) async {
      await target.parent.create(recursive: true);
      if (await target.exists()) {
        final safeCopy = File(
          p.join(
            preRestoreDir.path,
            backupRel.replaceAll('/', Platform.pathSeparator),
          ),
        );
        await safeCopy.parent.create(recursive: true);
        await target.copy(safeCopy.path);
      }
      final tmpTarget = File(
        '${target.path}.rb-restore-tmp-${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        await staged.copy(tmpTarget.path);
        if (await target.exists()) await target.delete();
        await tmpTarget.rename(target.path);
      } finally {
        if (await tmpTarget.exists()) {
          try {
            await tmpTarget.delete();
          } catch (_) {}
        }
      }
    }

    for (final item in stagedItems) {
      final relPath = item.meta['relativePath'].toString();
      final rootId = item.meta['rootId'].toString();
      final catName = item.meta['category'].toString();
      onProgress?.call(
        RewindBoxCenterProgress(
          phase: RewindBoxCenterPhase.restoring,
          completed: applyIndex,
          total: applyTotal,
          detail: p.basename(relPath),
        ),
      );
      await backupAndReplace(
        item.stagedFile,
        File(item.targetPath),
        '$rootId/$relPath',
      );
      restoredFiles++;
      if (catName == BackupCategory.saves.name) {
        restoredSaves++;
      } else if (catName == BackupCategory.savestates.name) {
        restoredSavestates++;
      } else {
        restoredConfigFiles++;
      }
      applyIndex++;
    }

    if (stagedDatabase != null) {
      onProgress?.call(
        RewindBoxCenterProgress(
          phase: RewindBoxCenterPhase.restoring,
          completed: applyIndex,
          total: applyTotal,
          detail: 'data.sqlite',
        ),
      );
      final dbFile = File(p.join(roots['userData']!, 'data.sqlite'));
      await SqliteService.closeDatabase();
      for (final suffix in const ['-wal', '-shm']) {
        final sidecar = File('${dbFile.path}$suffix');
        if (await sidecar.exists()) {
          try {
            await sidecar.delete();
          } catch (_) {}
        }
      }
      await backupAndReplace(stagedDatabase, dbFile, 'userData/data.sqlite');
      if (_isIos) {
        try {
          await IosLibraryRootRelocation.run();
        } catch (error) {
          _log.w(
            'RewindBox Center: post-restore container relocation skipped: $error',
          );
        }
      }
      restoredDatabase = true;
      restoredConfigFiles++;
      restoredFiles++;
      applyIndex++;
    }

    if (stagedPrefs != null) {
      onProgress?.call(
        RewindBoxCenterProgress(
          phase: RewindBoxCenterPhase.restoring,
          completed: applyIndex,
          total: applyTotal,
          detail: 'shared_preferences.json',
        ),
      );
      final decoded = jsonDecode(
        await stagedPrefs.readAsString(encoding: utf8),
      );
      if (decoded is Map) {
        restoredPrefsKeys = await _importFilteredPreferences(
          Map<String, dynamic>.from(decoded),
        );
      }
      restoredConfigFiles++;
      restoredFiles++;
    }

    return RewindBoxRestoreResult(
      restoredFiles: restoredFiles,
      restoredSaves: restoredSaves,
      restoredSavestates: restoredSavestates,
      restoredConfigFiles: restoredConfigFiles,
      restoredPrefsKeys: restoredPrefsKeys,
      restoredDatabase: restoredDatabase,
      preRestoreBackupPath: preRestoreDir.path,
    );
  }

  // ---------------------------------------------------------------------------
  // Automatic post-session mirror sync
  // ---------------------------------------------------------------------------

  /// Triggered cleanly after an embedded game session closes. Never throws and
  /// never deletes any local file inside RewindBox.
  static Future<void> syncAfterGameSessionIfEnabled() async {
    try {
      if (autoSyncDelay > Duration.zero) {
        await Future<void>.delayed(autoSyncDelay);
      }
      final settings = await loadSettings();
      if (!settings.keepLocalAndCloud || !settings.hasLinkedFolder) return;
      if (isBusy) return;
      await createOrUpdateBackup(isAutoSync: true);
    } catch (error) {
      _log.w('RewindBox Center auto-sync failed: $error');
      try {
        final current = await loadSettings();
        await saveSettings(current.copyWith(lastSyncError: error.toString()));
      } catch (_) {}
    }
  }
}
