import 'dart:io';
import 'dart:isolate';
import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as path;
import 'package:flutter_7zip/flutter_7zip.dart' as f7z;
import 'config_service.dart';
import '../utils/optimized_md5_utils.dart';
import 'package:neostation/services/logger_service.dart';

const List<String> _discDescriptorPriority = [
  '.m3u',
  '.cue',
  '.gdi',
  '.ccd',
  '.toc',
];

const Set<String> _nonRomAuxiliaryExtensions = {
  '.txt',
  '.nfo',
  '.md',
  '.pdf',
  '.jpg',
  '.jpeg',
  '.png',
  '.bmp',
  '.gif',
  '.xml',
  '.json',
  '.sav',
  '.srm',
  '.rtc',
  '.ips',
  '.bps',
  '.ups',
  '.xdelta',
  '.cht',
  '.sbi',
  '.sub',
};

const int _maxArchiveDiscEntries = 512;
const int _maxArchiveDiscBytes = 2 * 1024 * 1024 * 1024;

String? _pickPreferredDescriptor(Iterable<String> paths) {
  for (final ext in _discDescriptorPriority) {
    for (final p in paths) {
      if (path.extension(p).toLowerCase() == ext) return p;
    }
  }
  return null;
}

bool _isAuxiliaryEntry(String name) =>
    _nonRomAuxiliaryExtensions.contains(path.extension(name).toLowerCase());

String? _safeExtractTarget(String tempDirPath, String entryName) {
  final normalizedRoot = path.normalize(path.absolute(tempDirPath));
  final candidate = path.normalize(path.join(normalizedRoot, entryName));
  if (!path.isWithin(normalizedRoot, candidate)) return null;
  return candidate;
}

String? _extract7zFileInIsolate(String archivePath, String tempDirPath) {
  final archive = f7z.SZArchive.open(archivePath);
  try {
    bool hasDescriptor = false;
    int fileCount = 0;
    int totalBytes = 0;
    int bestRomIndex = -1;
    int bestRomSize = -1;
    int fallbackIndex = -1;
    int fallbackSize = -1;

    for (int i = 0; i < archive.numFiles; i++) {
      final file = archive.getFile(i);
      if (file.isDirectory) continue;
      if (_safeExtractTarget(tempDirPath, file.name) == null) continue;
      fileCount++;
      totalBytes += file.size;
      final ext = path.extension(file.name).toLowerCase();
      if (_discDescriptorPriority.contains(ext)) {
        hasDescriptor = true;
      }
      if (file.size > fallbackSize) {
        fallbackSize = file.size;
        fallbackIndex = i;
      }
      if (!_isAuxiliaryEntry(file.name) && file.size > bestRomSize) {
        bestRomSize = file.size;
        bestRomIndex = i;
      }
    }

    if (hasDescriptor &&
        fileCount <= _maxArchiveDiscEntries &&
        totalBytes <= _maxArchiveDiscBytes) {
      final extracted = <String>[];
      for (int i = 0; i < archive.numFiles; i++) {
        final file = archive.getFile(i);
        if (file.isDirectory) continue;
        final outPath = _safeExtractTarget(tempDirPath, file.name);
        if (outPath == null) continue;
        final outFile = File(outPath);
        if (!outFile.parent.existsSync()) {
          outFile.parent.createSync(recursive: true);
        }
        archive.extractToFile(i, outPath);
        extracted.add(outPath);
      }
      final preferred = _pickPreferredDescriptor(extracted);
      if (preferred != null) return preferred;
    }

    final chosenIndex = bestRomIndex != -1 ? bestRomIndex : fallbackIndex;
    if (chosenIndex != -1) {
      final file = archive.getFile(chosenIndex);
      final outPath = _safeExtractTarget(tempDirPath, file.name);
      if (outPath != null) {
        final outFile = File(outPath);
        if (!outFile.parent.existsSync()) {
          outFile.parent.createSync(recursive: true);
        }
        archive.extractToFile(chosenIndex, outPath);
        return outPath;
      }
    }

    return null;
  } finally {
    archive.dispose();
  }
}

String? _extractZipFileInIsolate(String zipPath, String tempDirPath) {
  InputFileStream? input;
  try {
    input = InputFileStream(zipPath);
    final archive = ZipDecoder().decodeStream(input);

    bool hasDescriptor = false;
    int fileCount = 0;
    int totalBytes = 0;
    ArchiveFile? bestRomFile;
    String? bestRomOutPath;
    ArchiveFile? fallbackFile;
    String? fallbackOutPath;
    final candidates = <(ArchiveFile, String)>[];

    for (final file in archive) {
      if (!file.isFile) continue;
      final candidate = _safeExtractTarget(tempDirPath, file.name);
      if (candidate == null) continue;
      candidates.add((file, candidate));
      fileCount++;
      totalBytes += file.size;
      if (_discDescriptorPriority.contains(
        path.extension(file.name).toLowerCase(),
      )) {
        hasDescriptor = true;
      }
      if (fallbackFile == null || file.size > fallbackFile.size) {
        fallbackFile = file;
        fallbackOutPath = candidate;
      }
      if (!_isAuxiliaryEntry(file.name) &&
          (bestRomFile == null || file.size > bestRomFile.size)) {
        bestRomFile = file;
        bestRomOutPath = candidate;
      }
    }

    if (hasDescriptor &&
        fileCount <= _maxArchiveDiscEntries &&
        totalBytes <= _maxArchiveDiscBytes) {
      final extracted = <String>[];
      for (final (file, outPath) in candidates) {
        final outFile = File(outPath);
        if (!outFile.parent.existsSync()) {
          outFile.parent.createSync(recursive: true);
        }
        final output = OutputFileStream(outPath);
        try {
          file.writeContent(output);
        } finally {
          output.closeSync();
        }
        extracted.add(outPath);
      }
      final preferred = _pickPreferredDescriptor(extracted);
      if (preferred != null) return preferred;
    }

    final chosenFile = bestRomFile ?? fallbackFile;
    final chosenOutPath = bestRomFile != null ? bestRomOutPath : fallbackOutPath;
    if (chosenFile != null && chosenOutPath != null) {
      final outFile = File(chosenOutPath);
      if (!outFile.parent.existsSync()) {
        outFile.parent.createSync(recursive: true);
      }
      final output = OutputFileStream(chosenOutPath);
      try {
        chosenFile.writeContent(output);
      } finally {
        output.closeSync();
      }
      return chosenOutPath;
    }
    return null;
  } finally {
    input?.closeSync();
  }
}

/// Service responsible for managing compressed archive operations (ZIP, 7z).
///
/// Primarily used to temporarily extract ROM files stored in archives before
/// passing them to emulators that do not support reading from compressed containers.
class ArchiveService {
  static final _log = LoggerService.instance;

  /// Extracts a ROM from a ZIP or 7z archive into a temporary system-specific directory.
  ///
  /// The extraction target is located at `user-data/temp/[systemFolderName]/[archiveName]`.
  /// Identifies and returns the path to the largest file within the archive,
  /// which is typically the actual ROM image.
  /// Returns null if extraction fails or no file is found.
  static Future<String?> extractRom(
    String archivePath,
    String systemFolderName,
  ) async {
    try {
      final userDataPath = await ConfigService.getUserDataPath();
      final archiveName = path.basename(archivePath);
      final extension = path.extension(archivePath).toLowerCase();

      final tempDirPath = path.join(
        userDataPath,
        'temp',
        systemFolderName,
        archiveName,
      );
      final tempDir = Directory(tempDirPath);

      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
      await tempDir.create(recursive: true);

      if (extension == '.7z') {
        return await _extract7z(archivePath, tempDirPath);
      } else {
        return await _extractZip(archivePath, tempDirPath);
      }
    } catch (e) {
      _log.e('Error extracting file $archivePath: $e');
      return null;
    }
  }

  /// Internal logic for 7z extraction using the native 7zip library.
  ///
  /// Handles Scoped Storage (SAF) on Android by copying the archive to a
  /// temporary file if necessary.
  static Future<String?> _extract7z(
    String archivePath,
    String tempDirPath,
  ) async {
    try {
      String pathToExtract = archivePath;
      bool isTempFile = false;

      if (Platform.isAndroid && archivePath.startsWith('content://')) {
        final tempFile = File(path.join(tempDirPath, 'temp_rom.7z'));
        final bytes = await OptimizedMd5Utils.readAllBytes(archivePath);
        await tempFile.writeAsBytes(bytes);
        pathToExtract = tempFile.path;
        isTempFile = true;
      }

      final largestFilePath = await Isolate.run(
        () => _extract7zFileInIsolate(pathToExtract, tempDirPath),
      );

      if (isTempFile) {
        await File(pathToExtract).delete();
      }

      return largestFilePath;
    } catch (e) {
      _log.e('Error extracting 7z $archivePath: $e');
      return null;
    }
  }

  /// Internal logic for ZIP extraction using streaming decode off the UI isolate.
  ///
  /// Falls back to reading bytes when an Android SAF `content://` URI is passed.
  static Future<String?> _extractZip(String zipPath, String tempDirPath) async {
    try {
      if (!(Platform.isAndroid && zipPath.startsWith('content://'))) {
        return await Isolate.run(
          () => _extractZipFileInIsolate(zipPath, tempDirPath),
        );
      }

      final bytes = await OptimizedMd5Utils.readAllBytes(zipPath);
      final archive = ZipDecoder().decodeBytes(bytes);

      bool hasDescriptor = false;
      int fileCount = 0;
      int totalBytes = 0;
      ArchiveFile? bestRomFile;
      String? bestRomPath;
      ArchiveFile? fallbackFile;
      String? fallbackPath;
      final candidates = <(ArchiveFile, String)>[];

      for (final file in archive) {
        if (!file.isFile) continue;
        final candidate = _safeExtractTarget(tempDirPath, file.name);
        if (candidate == null) continue;
        candidates.add((file, candidate));
        fileCount++;
        totalBytes += file.size;
        if (_discDescriptorPriority.contains(
          path.extension(file.name).toLowerCase(),
        )) {
          hasDescriptor = true;
        }
        if (fallbackFile == null || file.size > fallbackFile.size) {
          fallbackFile = file;
          fallbackPath = candidate;
        }
        if (!_isAuxiliaryEntry(file.name) &&
            (bestRomFile == null || file.size > bestRomFile.size)) {
          bestRomFile = file;
          bestRomPath = candidate;
        }
      }

      if (hasDescriptor &&
          fileCount <= _maxArchiveDiscEntries &&
          totalBytes <= _maxArchiveDiscBytes) {
        final extracted = <String>[];
        for (final (file, outPath) in candidates) {
          final outFile = File(outPath);
          await outFile.create(recursive: true);
          await outFile.writeAsBytes(file.content as List<int>);
          extracted.add(outPath);
        }
        final preferred = _pickPreferredDescriptor(extracted);
        if (preferred != null) return preferred;
      }

      final chosenFile = bestRomFile ?? fallbackFile;
      final chosenPath = bestRomFile != null ? bestRomPath : fallbackPath;
      if (chosenFile != null && chosenPath != null) {
        final outFile = File(chosenPath);
        await outFile.create(recursive: true);

        await outFile.writeAsBytes(chosenFile.content as List<int>);

        return chosenPath;
      }
      return null;
    } catch (e) {
      _log.e('Error extracting ZIP $zipPath: $e');
      return null;
    }
  }

  /// Test entry point for streaming ZIP extraction off the UI isolate.
  @visibleForTesting
  static Future<String?> extractZipForTesting(
    String zipPath,
    String tempDirPath,
  ) => _extractZip(zipPath, tempDirPath);

  /// Recursively deletes the temporary folder created during extraction.
  ///
  /// Should be called after the emulator process terminates to free up disk space.
  static Future<void> cleanupTempFolder(
    String systemFolderName,
    String zipPath,
  ) async {
    try {
      final userDataPath = await ConfigService.getUserDataPath();
      final zipName = path.basename(zipPath);
      final tempDirPath = path.join(
        userDataPath,
        'temp',
        systemFolderName,
        zipName,
      );
      final tempDir = Directory(tempDirPath);

      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    } catch (e) {
      _log.e('Error deleting temp folder: $e');
    }
  }
}
