import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:ui' show Rect;

/// Non-destructive, LRU-cached alpha bounding-box detector for scraped
/// `support-2D` PNG scans.
///
/// ScreenScraper media frequently include 5-12 % transparent padding around
/// the physical disc, UMD, or cartridge. Detecting the tight opaque rectangle
/// once allows the 3D shell frame to align the real scan edge-to-edge without
/// modifying any file on disk.
abstract final class SupportArtBounds {
  static const Rect full = Rect.fromLTWH(0, 0, 1, 1);
  static const int _maxEntries = 128;
  static const int _sampleWidth = 128;
  static const int _alphaThreshold = 18;

  static final LinkedHashMap<String, Rect> _cache = LinkedHashMap<String, Rect>();
  static final Map<String, Future<Rect>> _inFlight = <String, Future<Rect>>{};

  /// Returns the cached tight opaque [Rect] (in `0..1` fractions) if already
  /// measured, or `null` when not yet scanned.
  static Rect? cached(String? path) {
    if (path == null || path.isEmpty) return null;
    final hit = _cache.remove(path);
    if (hit != null) _cache[path] = hit;
    return hit;
  }

  /// Drops cached bounds for [path] after media files change on disk.
  static void evict(String path) {
    _cache.remove(path);
    _inFlight.remove(path);
  }

  /// Computes and caches the tight opaque bounding box of [path]. Falls back
  /// to [full] for opaque scans, minimal padding (< 2 %), degenerate images,
  /// or decode errors. Never alters the file on disk.
  static Future<Rect> measure(String? path) {
    if (path == null || path.isEmpty) return Future<Rect>.value(full);
    final hit = cached(path);
    if (hit != null) return Future<Rect>.value(hit);
    final pending = _inFlight[path];
    if (pending != null) return pending;
    final future = _compute(path);
    _inFlight[path] = future;
    future.whenComplete(() => _inFlight.remove(path));
    return future;
  }

  static Future<Rect> _compute(String path) async {
    Rect result = full;
    ui.Codec? codec;
    ui.FrameInfo? frame;
    try {
      final file = File(path);
      if (!await file.exists()) return full;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return full;
      codec = await ui.instantiateImageCodec(bytes, targetWidth: _sampleWidth);
      frame = await codec.getNextFrame();
      final img = frame.image;
      final w = img.width, h = img.height;
      if (w < 8 || h < 8) return full;
      final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return full;

      final pixels = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      var minX = w, minY = h, maxX = -1, maxY = -1;
      for (var y = 0; y < h; y++) {
        final row = y * w * 4;
        for (var x = 0; x < w; x++) {
          if (pixels[row + x * 4 + 3] > _alphaThreshold) {
            if (x < minX) minX = x;
            if (x > maxX) maxX = x;
            if (y < minY) minY = y;
            if (y > maxY) maxY = y;
          }
        }
      }
      if (maxX < minX || maxY < minY) return full;

      // Keep a 1-sample cushion so anti-aliased silhouettes are never clipped.
      minX = math.max(0, minX - 1);
      minY = math.max(0, minY - 1);
      maxX = math.min(w - 1, maxX + 1);
      maxY = math.min(h - 1, maxY + 1);

      final fracW = (maxX - minX + 1) / w;
      final fracH = (maxY - minY + 1) / h;

      // Guard against degenerate transparent artifacts or negligible (< 2 %) margins.
      if (fracW < 0.2 || fracH < 0.2) return full;
      final trimmedX = 1.0 - fracW;
      final trimmedY = 1.0 - fracH;
      if (trimmedX < 0.02 && trimmedY < 0.02) return full;

      result = Rect.fromLTWH(minX / w, minY / h, fracW, fracH);
    } catch (_) {
      result = full;
    } finally {
      frame?.image.dispose();
      codec?.dispose();
    }
    _cache[path] = result;
    while (_cache.length > _maxEntries) {
      _cache.remove(_cache.keys.first);
    }
    return result;
  }
}
