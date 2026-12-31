import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../services/logger_service.dart';

/// Fast, streaming-safe detector for legacy PS Vita Vitamin dumps
/// (`sce_module/steroid.suprx`) inside `.vpk` / `.zip` archives.
///
/// Reads only the ZIP End-of-Central-Directory (supporting both ZIP32 and
/// ZIP64) and Central Directory headers via [RandomAccessFile], keeping memory
/// usage bounded even on multi-gigabyte packages.
abstract final class VitaVitaminDetector {
  static final _log = LoggerService.instance;

  static const int _eocdMinSize = 22;
  static const int _eocdMaxComment = 65535;
  static const int _zip64LocatorSize = 20;
  static const int _zip64EocdMinSize = 56;
  static const int _centralDirHeaderSize = 46;
  static const int _maxCentralDirBytes = 64 * 1024 * 1024;

  static const int _sigEocd = 0x06054b50;
  static const int _sigZip64Locator = 0x07064b50;
  static const int _sigZip64Eocd = 0x06064b50;
  static const int _sigCentralDirFile = 0x02014b50;

  @visibleForTesting
  static bool isVitaminEntryPath(String entryPath) {
    var normalized = entryPath.replaceAll('\\', '/').toLowerCase();
    while (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized == 'sce_module/steroid.suprx' ||
        normalized.endsWith('/sce_module/steroid.suprx');
  }

  /// Returns `true` when [archivePath] is a ZIP/VPK archive containing
  /// Vitamin's `sce_module/steroid.suprx` loader. Never throws.
  static Future<bool> isVitaminArchive(String archivePath) async {
    RandomAccessFile? raf;
    try {
      final file = File(archivePath);
      if (!await file.exists()) return false;
      raf = await file.open(mode: FileMode.read);
      final fileLength = await raf.length();
      if (fileLength < _eocdMinSize) return false;

      final tailLength = math.min(fileLength, _eocdMinSize + _eocdMaxComment);
      final tailStart = fileLength - tailLength;
      await raf.setPosition(tailStart);
      final tail = await raf.read(tailLength);
      if (tail.length < _eocdMinSize) return false;

      final tailData = ByteData.sublistView(tail);
      var eocdIndex = -1;
      for (var i = tail.length - _eocdMinSize; i >= 0; i--) {
        if (tailData.getUint32(i, Endian.little) == _sigEocd) {
          final commentLen = tailData.getUint16(i + 20, Endian.little);
          if (i + _eocdMinSize + commentLen == tail.length) {
            eocdIndex = i;
            break;
          }
        }
      }
      if (eocdIndex < 0) return false;

      var cdSize = tailData.getUint32(eocdIndex + 12, Endian.little);
      var cdOffset = tailData.getUint32(eocdIndex + 16, Endian.little);
      final eocdFilePos = tailStart + eocdIndex;

      if (cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF) {
        final locatorPos = eocdFilePos - _zip64LocatorSize;
        if (locatorPos < 0) return false;
        await raf.setPosition(locatorPos);
        final locBytes = await raf.read(_zip64LocatorSize);
        if (locBytes.length < _zip64LocatorSize) return false;
        final locData = ByteData.sublistView(locBytes);
        if (locData.getUint32(0, Endian.little) != _sigZip64Locator) {
          return false;
        }
        final zip64EocdOffset = _readUint64LE(locData, 8);
        if (zip64EocdOffset < 0 ||
            zip64EocdOffset + _zip64EocdMinSize > fileLength) {
          return false;
        }
        await raf.setPosition(zip64EocdOffset);
        final z64Bytes = await raf.read(_zip64EocdMinSize);
        if (z64Bytes.length < _zip64EocdMinSize) return false;
        final z64Data = ByteData.sublistView(z64Bytes);
        if (z64Data.getUint32(0, Endian.little) != _sigZip64Eocd) {
          return false;
        }
        cdSize = _readUint64LE(z64Data, 40);
        cdOffset = _readUint64LE(z64Data, 48);
      }

      if (cdOffset < 0 ||
          cdSize <= 0 ||
          cdSize > _maxCentralDirBytes ||
          cdOffset + cdSize > fileLength) {
        return false;
      }

      await raf.setPosition(cdOffset);
      final cdBytes = await raf.read(cdSize);
      if (cdBytes.length < _centralDirHeaderSize) return false;
      final cdData = ByteData.sublistView(cdBytes);

      var pos = 0;
      while (pos + _centralDirHeaderSize <= cdBytes.length) {
        if (cdData.getUint32(pos, Endian.little) != _sigCentralDirFile) {
          break;
        }
        final nameLen = cdData.getUint16(pos + 28, Endian.little);
        final extraLen = cdData.getUint16(pos + 30, Endian.little);
        final commentLen = cdData.getUint16(pos + 32, Endian.little);
        final nameStart = pos + _centralDirHeaderSize;
        final nameEnd = nameStart + nameLen;
        if (nameEnd > cdBytes.length) break;

        final entryName = utf8.decode(
          Uint8List.sublistView(cdBytes, nameStart, nameEnd),
          allowMalformed: true,
        );
        if (isVitaminEntryPath(entryName)) {
          return true;
        }
        pos = nameEnd + extraLen + commentLen;
      }
      return false;
    } catch (e) {
      _log.w('VitaVitaminDetector failed to inspect $archivePath: $e');
      return false;
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  static int _readUint64LE(ByteData data, int offset) {
    final lo = data.getUint32(offset, Endian.little);
    final hi = data.getUint32(offset + 4, Endian.little);
    if (hi > 0x7FFFFFFF) return -1;
    return lo + hi * 0x100000000;
  }
}
