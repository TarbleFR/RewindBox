import 'dart:io';

import '../config_service.dart';
import '../game_box/game_box_regions.dart';

/// Media resolution helpers for ScreenScraper downloads.
///
/// Resolves the on-disk media directory (cached), maps API media-type names to
/// NeoStation folder names, selects the best regional/language asset from an API
/// response, and checks whether an asset already exists locally. Extracted
/// verbatim from [ScreenScraperService]; behaviour is unchanged. Sole owner of
/// the media-directory cache; performs no network I/O (the HTTP downloaders stay
/// on the facade until the client collaborator is extracted).
class ScreenscraperMediaResolver {
  ScreenscraperMediaResolver._();

  static String? _cachedMediaDirectory;

  /// Retrieves the directory path for downloaded media assets.
  static Future<String> getMediaDirectory() async {
    if (_cachedMediaDirectory != null) {
      return _cachedMediaDirectory!;
    }

    final mediaPath = await ConfigService.getMediaPath();
    final mediaDir = Directory(mediaPath);
    if (!await mediaDir.exists()) {
      await mediaDir.create(recursive: true);
    }
    _cachedMediaDirectory = mediaDir.path;

    return _cachedMediaDirectory!;
  }

  /// Maps API media type names to NeoStation folder names.
  static String mapMediaTypeToFolder(String mediaType) {
    switch (mediaType) {
      case 'fanart':
        return 'fanarts';
      case 'ss':
        return 'screenshots';
      case 'video':
        return 'videos';
      case 'wheel':
        return 'wheels';
      case 'box2D':
        return 'box2d';
      case 'manuel':
        return 'manuals';
      // Faces of the 3D box (docs/game-box-3d.md § 6).
      case 'box-2D-back':
        return 'box2dback';
      case 'box-2D-side':
        return 'box2dside';
      case 'support-2D':
        return 'support2d';
      default:
        return mediaType;
    }
  }

  /// ScreenScraper types searched for one media setting, the HD variant
  /// first where ScreenScraper has one (and normalized H.264 video first).
  static List<String> typesOf(String mediaType) => switch (mediaType) {
        'wheel' => const ['wheel-hd', 'wheel'],
        'ss' => const ['ss-hd', 'ss'],
        'box2D' => const ['box-2D'],
        'video' => const ['video-normalized', 'video'],
        _ => [mediaType],
      };

  /// Every variant ScreenScraper lists for one media setting (all regions).
  static List<Map<String, dynamic>> candidatesOf(List<dynamic> medias, String mediaType) {
    final types = typesOf(mediaType);
    return [
      for (final m in medias)
        if (m is Map && types.contains(m['type'])) Map<String, dynamic>.from(m),
    ];
  }

  /// Settings whose picture carries text: box faces, title logo, manual.
  static const textMedia = {'box2D', 'box-2D-back', 'box-2D-side', 'support-2D', 'wheel', 'manuel'};

  /// Whether a [region] print of a [mediaType] is in [language]: a French
  /// cover or manual is the France edition's (docs/game-box-3d.md § 19).
  /// English is the default of most scans and gets no preference.
  static bool printsLanguage(String mediaType, String region, String language) =>
      language != 'en' && textMedia.contains(mediaType) && GameBoxRegions.languageOfRegion(region) == language;

  /// Selects the best media asset from a list based on region and language priority.
  ///
  /// Priority: World > US > EU > Others > Asia.
  static Map<String, dynamic>? selectBestMedia(
    List<dynamic> medias,
    String mediaType, {
    String? preferredLanguage,
    Map<String, int> regionPriority = const {},
  }) {
    if (medias.isEmpty) return null;

    final typesToSearch = typesOf(mediaType);

    const defaultLanguageHierarchy = ['en', 'es', 'fr', 'de', 'it', 'pt', 'jp'];

    Map<String, dynamic>? bestMedia;
    int bestPriority = -1;

    final candidates = medias
        .where((m) => typesToSearch.contains(m['type']))
        .toList();

    for (final media in candidates) {
      final region = media['region']?.toString() ?? '';
      final regionValue = regionPriority[region] ?? 5;

      int languageBonus = 0;
      final mediaLang = media['langue']?.toString() ?? '';

      if (preferredLanguage != null && preferredLanguage.isNotEmpty) {
        if (mediaLang == preferredLanguage) {
          languageBonus = 200;
        } else if (printsLanguage(mediaType, region, preferredLanguage)) {
          languageBonus = 150;
        }
      } else {
        final langIndex = defaultLanguageHierarchy.indexOf(mediaLang);
        if (langIndex != -1) {
          languageBonus = (defaultLanguageHierarchy.length - langIndex) * 10;
        }
      }

      final String rawType = media['type']?.toString() ?? '';
      final bool isPreferredVariant =
          rawType.endsWith('-hd') || rawType == 'video-normalized';
      final int totalPriority =
          regionValue + languageBonus + (isPreferredVariant ? 1 : 0);

      if (totalPriority > bestPriority) {
        bestPriority = totalPriority;
        bestMedia = media as Map<String, dynamic>;
      }
    }

    return bestMedia;
  }
}
