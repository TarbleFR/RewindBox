import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The selected game's gameplay video behind the carousel of a playlist,
/// instead of the plain background (black with the OLED theme).
///
/// On by default; the view-mode menu of a playlist switches it (carousel
/// view). The video only plays once the selection rests on a game that has
/// one, without sound unless the playlist's preview sound is on, and never in
/// Low Power Mode or with reduced motion (docs/playlist-navigation.md).
class CarouselVideoBackground {
  CarouselVideoBackground._();

  static const preferenceKey = 'NeoStation.Playlist.CarouselVideoBackground';

  /// Current choice. Starts on; [load] reads the saved one.
  static final ValueNotifier<bool> enabled = ValueNotifier<bool>(true);

  static bool _loaded = false;

  /// Reads the saved choice once (the first playlist that needs it).
  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      enabled.value = prefs.getBool(preferenceKey) ?? true;
    } catch (_) {
      // The default stays.
    }
  }

  /// Switches the video background and saves the choice.
  static Future<void> set(bool value) async {
    _loaded = true;
    enabled.value = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(preferenceKey, value);
    } catch (_) {
      // Kept for this session only.
    }
  }

  @visibleForTesting
  static void debugReset({bool value = true}) {
    _loaded = false;
    enabled.value = value;
  }
}
