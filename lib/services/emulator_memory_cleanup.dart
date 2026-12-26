import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

/// Releases process-wide Flutter frontend image caches on emulator launch and
/// session teardown so switching consoles inside the same iOS process does not
/// keep stale decoded artwork pinned alongside the next core's memory.
abstract final class EmulatorMemoryCleanup {
  @visibleForTesting
  static void Function(String stage)? debugOnRelease;

  static void releaseFrontendCaches({required String stage}) {
    debugOnRelease?.call(stage);
    try {
      final cache = PaintingBinding.instance.imageCache;
      cache.clear();
      cache.clearLiveImages();
    } on FlutterError {
      // No Flutter binding initialized (e.g. pure-Dart unit test).
    }
  }
}
