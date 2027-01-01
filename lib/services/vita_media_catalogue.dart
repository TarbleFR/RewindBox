import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'logger_service.dart';
import 'nintendo_eshop_catalogue.dart';

/// Free, legal, zero-API-key fallback metadata and media sources for PlayStation
/// Vita games, returning a ScreenScraper-shaped `jeu` map (`noms`, `synopsis`,
/// `dates`, `editeur`, `medias`) so the existing scraper pipeline validates and
/// saves every asset uniformly.
///
/// Sources queried strictly on demand for media types ScreenScraper still lacks:
/// 1. **Sony PlayStation Store public catalogue** (`store.playstation.com`,
///    Chihiro endpoints) — official MP4 trailers (`promomedia` / `mediaList`),
///    widescreen promotional artwork & screenshots, and localized metadata.
/// 2. **Steam Store public storefront API** (`store.steampowered.com`) — for
///    multiplatform titles matched by exact normalized title: high-resolution
///    key-art wallpapers (`library_hero.jpg` / `background_raw`), transparent
///    logos (`logo.png` -> `wheel`), and 1080p screenshots.
/// 3. **Libretro Thumbnails open-source repository**
///    (`thumbnails.libretro.com/Sony - PlayStation Vita/`) — community-curated
///    gameplay screenshots (`Named_Snaps`) and covers (`Named_Boxarts`).
/// 4. **Internet Archive public API** (`archive.org`) — preserved official game
///    trailers / gameplay previews (H.264 `.mp4`, 300 KiB – 35 MiB, <= 4 min),
///    queried only when a preview video is still missing after ScreenScraper
///    and PlayStation Store.
///
/// Only game titles or Title IDs are sent; no user credentials or third-party
/// API keys are needed, and no copyrighted assets are bundled in RewindBox.
abstract final class VitaMediaCatalogue {
  static final _log = LoggerService.instance;

  static const String psnHost = 'store.playstation.com';
  static const String steamStoreHost = 'store.steampowered.com';
  static const String steamAssetsHost = 'shared.fastly.steamstatic.com';
  static const String libretroHost = 'thumbnails.libretro.com';
  static const String archiveHost = 'archive.org';

  static const String _userAgent = 'RewindBox/1.0 (+https://github.com/TarbleFR/RewindBox)';

  /// Media types this catalogue can fill.
  static const Set<String> mediaTypes = {'fanart', 'video', 'ss', 'wheel', 'box2D'};

  /// Direct-HTTPS CDN hosts fetched without touching ScreenScraper's client
  /// or daily quota.
  static const Set<String> _exactMediaHosts = {
    'nsx.np.dl.playstation.net',
    'apollo2.dl.playstation.net',
    'vulcan.dl.playstation.net',
    'image.api.playstation.com',
    'd1v33d7b5ul6gp.cloudfront.net',
    'shared.fastly.steamstatic.com',
    'shared.akamai.steamstatic.com',
    'store.akamai.steamstatic.com',
    'cdn.akamai.steamstatic.com',
    'cdn.cloudflare.steamstatic.com',
    'thumbnails.libretro.com',
    'archive.org',
  };

  /// Maximum bytes streamed for an external image (20 MiB) or video (35 MiB).
  static const int maxImageBytes = 20 * 1024 * 1024;
  static const int maxVideoBytes = 35 * 1024 * 1024;
  static const int minArchiveVideoBytes = 300 * 1024;
  static const double minArchiveVideoSeconds = 12.0;
  static const double maxArchiveVideoSeconds = 240.0;

  /// Pause between catalogue requests to stay polite to public endpoints.
  static Duration interval = const Duration(milliseconds: 250);

  @visibleForTesting
  static http.Client? clientOverride;

  static final Map<String, Future<Map<String, dynamic>?>> _answers = {};
  static final Map<String, Future<Map<String, List<_LibretroEntry>>>> _libretroIndexes = {};
  static Future<void> _turn = Future.value();

  @visibleForTesting
  static void clearCache() {
    _answers.clear();
    _libretroIndexes.clear();
  }

  /// Whether [uri] points to one of the trusted direct-HTTPS media hosts owned
  /// by this catalogue (bypassing ScreenScraper's quota and auth).
  static bool isDirectMediaUri(Uri uri) {
    if (uri.scheme != 'https') return false;
    final host = uri.host.toLowerCase();
    if (_exactMediaHosts.contains(host)) return true;
    return host.endsWith('.archive.org');
  }

  /// Downloads a validated-host media file with bounded streaming so oversized
  /// remote payloads can never exhaust device memory.
  static Future<http.Response> fetchMedia(
    Uri uri, {
    required bool isVideo,
  }) async {
    if (!isDirectMediaUri(uri)) {
      return http.Response('Disallowed media host', 403);
    }
    final limit = isVideo ? maxVideoBytes : maxImageBytes;
    final client = clientOverride ?? http.Client();
    try {
      final request = http.Request('GET', uri)..headers['User-Agent'] = _userAgent;
      final streamed = await client
          .send(request)
          .timeout(Duration(seconds: isVideo ? 25 : 20));
      if (streamed.statusCode != 200) {
        return http.Response('', streamed.statusCode, headers: streamed.headers);
      }
      final declaredLen = int.tryParse(streamed.headers['content-length'] ?? '');
      if (declaredLen != null && declaredLen > limit) {
        _log.w('VitaMediaCatalogue: skipped oversized payload ($declaredLen B) from $uri');
        return http.Response('', 413, headers: streamed.headers);
      }
      final out = BytesBuilder(copy: false);
      await for (final chunk in streamed.stream.timeout(
        Duration(seconds: isVideo ? 60 : 25),
      )) {
        out.add(chunk);
        if (out.length > limit) {
          _log.w('VitaMediaCatalogue: aborted oversized stream (>$limit B) from $uri');
          return http.Response('', 413, headers: streamed.headers);
        }
      }
      return http.Response.bytes(
        out.takeBytes(),
        200,
        headers: streamed.headers,
      );
    } finally {
      if (clientOverride == null) client.close();
    }
  }

  /// Looks up missing PS Vita metadata and media across the free legal public
  /// sources and returns a ScreenScraper-shaped `jeu` map, or null when nothing
  /// matching is found.
  static Future<Map<String, dynamic>?> gameInfo({
    required String title,
    String? titleId,
    String? language,
    Set<String> neededMediaTypes = mediaTypes,
    bool needMetadata = false,
  }) {
    final cleanTitle = cleanSearchTitle(title);
    final normalizedTitleId = titleId?.trim().toUpperCase() ?? '';
    final wantedTypes = neededMediaTypes.intersection(mediaTypes);
    if (cleanTitle.isEmpty || (wantedTypes.isEmpty && !needMetadata)) {
      return Future.value(null);
    }

    final lang = _normalizeLang(language);
    final sortedTypes = wantedTypes.toList()..sort();
    final key =
        '${NintendoEshopCatalogue.sameTitleKey(cleanTitle)}|$normalizedTitleId|$lang|$needMetadata|${sortedTypes.join(',')}';
    return _answers[key] ??= _lookUp(
      key: key,
      cleanTitle: cleanTitle,
      titleId: normalizedTitleId.isEmpty ? null : normalizedTitleId,
      language: lang,
      neededTypes: wantedTypes,
      needMetadata: needMetadata,
    );
  }

  static Future<Map<String, dynamic>?> _lookUp({
    required String key,
    required String cleanTitle,
    required String? titleId,
    required String language,
    required Set<String> neededTypes,
    required bool needMetadata,
  }) async {
    var hadTransientFailure = false;
    final medias = <Map<String, String>>[];
    final foundTypes = <String>{};
    Map<String, dynamic>? metadataFields;

    void addMedia(String type, String url, {String region = 'wor', String? format}) {
      final parsed = Uri.tryParse(url);
      if (parsed == null || !isDirectMediaUri(parsed)) return;
      final fmt = format ?? (type == 'video' ? 'mp4' : _formatOfUrl(url));
      medias.add({
        'type': type,
        'format': fmt,
        'region': region,
        'url': url,
      });
      foundTypes.add(type == 'box-2D' ? 'box2D' : type);
    }

    // 1. Steam Store Public API (first for HD key-art fanart + transparent logo
    //    on multiplatform Vita titles, exact normalized title match only).
    final wantsSteam =
        neededTypes.contains('fanart') ||
        neededTypes.contains('wheel') ||
        neededTypes.contains('ss');
    if (wantsSteam) {
      try {
        final steam = await _querySteamStore(
          cleanTitle,
          wantFanart: neededTypes.contains('fanart'),
          wantWheel: neededTypes.contains('wheel'),
          wantScreenshot: neededTypes.contains('ss'),
        );
        if (steam != null) {
          if (steam.fanartUrl != null && neededTypes.contains('fanart')) {
            // 'wor' region outranks fallback promo screenshots.
            addMedia('fanart', steam.fanartUrl!, region: 'wor');
          }
          if (steam.wheelUrl != null && neededTypes.contains('wheel')) {
            addMedia('wheel', steam.wheelUrl!, region: 'wor', format: 'png');
          }
          if (steam.screenshotUrl != null && neededTypes.contains('ss')) {
            addMedia('ss', steam.screenshotUrl!, region: 'wor');
          }
        }
      } catch (e) {
        hadTransientFailure = true;
        _log.w('VitaMediaCatalogue: Steam lookup failed for "$cleanTitle": $e');
      }
    }

    // 2. Sony PlayStation Store public catalogue (Chihiro): official MP4
    //    trailers, promo widescreen screenshots/art, and localized metadata.
    final wantsPsn =
        needMetadata ||
        (neededTypes.contains('video') && !foundTypes.contains('video')) ||
        (neededTypes.contains('fanart') && !foundTypes.contains('fanart')) ||
        (neededTypes.contains('ss') && !foundTypes.contains('ss'));
    if (wantsPsn) {
      try {
        final psn = await _queryPlayStationStore(
          cleanTitle,
          titleId: titleId,
          language: language,
          wantVideo: neededTypes.contains('video') && !foundTypes.contains('video'),
          wantArt:
              (neededTypes.contains('fanart') && !foundTypes.contains('fanart')) ||
              (neededTypes.contains('ss') && !foundTypes.contains('ss')),
        );
        if (psn != null) {
          if (psn.videoUrl != null && neededTypes.contains('video')) {
            addMedia('video', psn.videoUrl!, region: psn.region, format: 'mp4');
          }
          if (psn.screenshotUrl != null &&
              neededTypes.contains('ss') &&
              !foundTypes.contains('ss')) {
            addMedia('ss', psn.screenshotUrl!, region: psn.region);
          }
          if (psn.fanartUrl != null &&
              neededTypes.contains('fanart') &&
              !foundTypes.contains('fanart')) {
            addMedia('fanart', psn.fanartUrl!, region: psn.region);
          }
          if (needMetadata) {
            metadataFields = psn.toMetadataMap(language);
          }
        }
      } catch (e) {
        hadTransientFailure = true;
        _log.w('VitaMediaCatalogue: PlayStation Store lookup failed for "$cleanTitle": $e');
      }
    }

    // 3. Libretro Thumbnails open-source repository (Sony - PlayStation Vita):
    //    413 screenshots (Named_Snaps) and 2,347 covers (Named_Boxarts).
    final needLibretroSnap =
        neededTypes.contains('ss') && !foundTypes.contains('ss');
    final needLibretroBox =
        neededTypes.contains('box2D') && !foundTypes.contains('box2D');
    if (needLibretroSnap || needLibretroBox) {
      try {
        if (needLibretroSnap) {
          final snapUrl = await _queryLibretroThumbnail(
            cleanTitle,
            folder: 'Named_Snaps',
            language: language,
          );
          if (snapUrl != null) {
            addMedia('ss', snapUrl, region: 'wor', format: 'png');
          }
        }
        if (needLibretroBox) {
          final boxUrl = await _queryLibretroThumbnail(
            cleanTitle,
            folder: 'Named_Boxarts',
            language: language,
          );
          if (boxUrl != null) {
            addMedia('box-2D', boxUrl, region: 'wor', format: 'png');
          }
        }
      } catch (e) {
        hadTransientFailure = true;
        _log.w('VitaMediaCatalogue: Libretro Thumbnails lookup failed for "$cleanTitle": $e');
      }
    }

    // 4. Internet Archive public API: preserved official trailers / gameplay
    //    previews (H.264 MP4, strictly filtered, <= 35 MiB, <= 4 min).
    if (neededTypes.contains('video') && !foundTypes.contains('video')) {
      try {
        final archiveVideo = await _queryArchiveTrailer(cleanTitle);
        if (archiveVideo != null) {
          addMedia('video', archiveVideo, region: 'wor', format: 'mp4');
        }
      } catch (e) {
        hadTransientFailure = true;
        _log.w('VitaMediaCatalogue: Internet Archive video lookup failed for "$cleanTitle": $e');
      }
    }

    if (medias.isEmpty && metadataFields == null) {
      if (hadTransientFailure) _answers.remove(key);
      return null;
    }

    return {
      ...?metadataFields,
      if (metadataFields == null)
        'noms': [
          {'region': 'wor', 'text': cleanTitle},
        ],
      'medias': medias,
    };
  }

  // ---------------- 1. Sony PlayStation Store (Chihiro) ----------------

  static const Map<String, (String country, String lang, String region)>
  _psnStorefronts = {
    'fr': ('FR', 'fr', 'eu'),
    'de': ('DE', 'de', 'eu'),
    'es': ('ES', 'es', 'eu'),
    'it': ('IT', 'it', 'eu'),
    'pt': ('PT', 'pt', 'eu'),
    'ja': ('JP', 'ja', 'jp'),
    'jp': ('JP', 'ja', 'jp'),
    'en': ('US', 'en', 'us'),
  };

  static final RegExp _psnExcludedTypeRe = RegExp(
    r'\b(add-?on|dlc|avatar|theme|soundtrack|music|wallpaper|map|level|weapons?|'
    r'character|item|pack|costume|extension|combo|pass|sticker|kit|episode|'
    r'demo|démo|trial|évaluation|bundle)\b',
    caseSensitive: false,
  );

  static Future<_PsnResult?> _queryPlayStationStore(
    String title, {
    required String? titleId,
    required String language,
    required bool wantVideo,
    required bool wantArt,
  }) async {
    final primary = _psnStorefronts[language] ?? ('US', 'en', 'us');
    final stores = <(String, String, String)>[
      primary,
      if (primary.$1 != 'US') ('US', 'en', 'us'),
    ];

    final wantedKey = NintendoEshopCatalogue.sameTitleKey(title);
    String? bestVideo;
    String? bestFanart;
    String? bestScreenshot;
    String bestRegion = primary.$3;
    String? metaTitle;
    String? metaSynopsis;
    String? metaPublisher;
    String? metaReleaseDate;
    final inspectedIds = <String>{};

    for (final (country, lang, region) in stores) {
      final searchUri = Uri.https(
        psnHost,
        '/store/api/chihiro/00_09_000/tumbler/$country/$lang/999/${Uri.encodeComponent(title)}',
        {'suggested_size': '15', 'mode': 'game'},
      );
      final searchResp = await _get(searchUri);
      if (searchResp.statusCode != 200) continue;
      final decoded = jsonDecode(utf8.decode(searchResp.bodyBytes, allowMalformed: true));
      final rawLinks = decoded is Map ? decoded['links'] : null;
      if (rawLinks is! List || rawLinks.isEmpty) continue;

      final candidates = <({String id, int score})>[];
      for (final item in rawLinks.whereType<Map>()) {
        final cid = item['id']?.toString().trim() ?? '';
        if (cid.isEmpty || inspectedIds.contains(cid)) continue;
        final name = item['name']?.toString() ?? '';
        final contentType = item['game_contentType']?.toString() ?? '';
        final plats = (item['playable_platform'] as List?)
                ?.map((p) => p.toString().toLowerCase())
                .toList() ??
            const <String>[];

        final exactTitleId =
            titleId != null && cid.toUpperCase().contains(titleId.toUpperCase());
        final exactName =
            NintendoEshopCatalogue.sameTitleKey(name) == wantedKey;
        if (!exactTitleId && !exactName) continue;

        final isExcludedContent = _psnExcludedTypeRe.hasMatch(contentType);
        final isVita = plats.any((p) => p.contains('vita')) &&
            !plats.every((p) => p.contains('psp'));
        final isPlayStationConsole =
            isVita || plats.any((p) => p.contains('ps3') || p.contains('ps4') || p.contains('ps5'));
        if (!isPlayStationConsole) continue;

        // Skip add-ons/DLC/avatars/themes unless matched by exact Title ID
        // AND not an add-on suffix.
        if (isExcludedContent &&
            !contentType.toLowerCase().contains('psn game') &&
            !contentType.toLowerCase().contains('full game') &&
            !contentType.toLowerCase().contains('jeu complet') &&
            contentType.toLowerCase() != 'game' &&
            contentType.toLowerCase() != 'jeu') {
          continue;
        }

        var score = 0;
        if (exactTitleId) score += 1000;
        if (isVita) score += 500;
        if (exactName) score += 200;
        if (!isExcludedContent) score += 100;
        candidates.add((id: cid, score: score));
      }

      if (candidates.isEmpty) continue;
      candidates.sort((a, b) => b.score.compareTo(a.score));

      var checked = 0;
      for (final cand in candidates) {
        if (checked >= 2) break;
        if (!inspectedIds.add(cand.id)) continue;
        checked++;

        final containerUri = Uri.https(
          psnHost,
          '/store/api/chihiro/00_09_000/container/$country/$lang/999/${Uri.encodeComponent(cand.id)}',
        );
        final containerResp = await _get(containerUri);
        if (containerResp.statusCode != 200) continue;
        final cd = jsonDecode(utf8.decode(containerResp.bodyBytes, allowMalformed: true));
        if (cd is! Map) continue;

        metaTitle ??= _cleanText(cd['name']?.toString());
        metaSynopsis ??= _stripHtml(cd['long_desc']?.toString());
        metaPublisher ??= _cleanText(cd['provider_name']?.toString());
        metaReleaseDate ??= _parseIsoDate(cd['release_date']?.toString());

        final extracted = _extractPsnMedia(cd);
        if (bestVideo == null && extracted.videos.isNotEmpty) {
          bestVideo = extracted.videos.first;
          bestRegion = region;
        }
        if (extracted.widescreenImages.isNotEmpty) {
          bestScreenshot ??= extracted.widescreenImages.first;
          bestFanart ??= extracted.widescreenImages.length > 1
              ? extracted.widescreenImages[1]
              : extracted.widescreenImages.first;
          bestRegion = region;
        }

        final videoSatisfied = !wantVideo || bestVideo != null;
        final artSatisfied = !wantArt || (bestFanart != null && bestScreenshot != null);
        if (videoSatisfied && artSatisfied) break;
      }

      final videoSatisfied = !wantVideo || bestVideo != null;
      final artSatisfied = !wantArt || (bestFanart != null && bestScreenshot != null);
      if (videoSatisfied && artSatisfied) break;
    }

    if (bestVideo == null &&
        bestFanart == null &&
        bestScreenshot == null &&
        metaSynopsis == null) {
      return null;
    }

    return _PsnResult(
      title: metaTitle,
      synopsis: metaSynopsis,
      publisher: metaPublisher,
      releaseDate: metaReleaseDate,
      videoUrl: bestVideo,
      fanartUrl: bestFanart,
      screenshotUrl: bestScreenshot,
      region: bestRegion,
    );
  }

  static ({List<String> videos, List<String> widescreenImages}) _extractPsnMedia(
    Map<dynamic, dynamic> container,
  ) {
    final videos = <String>[];
    final images = <String>[];

    void considerUrl(String? rawUrl) {
      if (rawUrl == null || rawUrl.isEmpty) return;
      var normalized = rawUrl.trim();
      if (normalized.startsWith('http://')) {
        normalized = 'https://${normalized.substring(7)}';
      }
      final uri = Uri.tryParse(normalized);
      if (uri == null || !isDirectMediaUri(uri)) return;
      final lowerPath = uri.path.toLowerCase();
      if (lowerPath.endsWith('.mp4')) {
        if (!videos.contains(normalized)) videos.add(normalized);
      } else if (lowerPath.endsWith('.jpg') ||
          lowerPath.endsWith('.jpeg') ||
          lowerPath.endsWith('.png')) {
        if (!images.contains(normalized)) images.add(normalized);
      }
    }

    final promomedia = container['promomedia'];
    if (promomedia is List) {
      for (final promo in promomedia.whereType<Map>()) {
        final materials = promo['materials'];
        if (materials is! List) continue;
        for (final mat in materials.whereType<Map>()) {
          final urls = mat['urls'];
          if (urls is! List) continue;
          for (final uo in urls.whereType<Map>()) {
            considerUrl(uo['url']?.toString());
          }
        }
      }
    }

    final mediaList = container['mediaList'];
    if (mediaList is Map) {
      final previews = mediaList['previews'];
      if (previews is List) {
        for (final prev in previews.whereType<Map>()) {
          considerUrl(prev['streamUrl']?.toString() ?? prev['url']?.toString());
        }
      }
      final shots = mediaList['screenshots'];
      if (shots is List) {
        for (final shot in shots.whereType<Map>()) {
          considerUrl(shot['url']?.toString());
        }
      }
    }

    // Fallback: official trailer banner frame in `media_layouts` when
    // `promomedia` / `mediaList` had no still screenshots (e.g., older PSN
    // titles like Dungeon Hunter: Alliance).
    if (images.isEmpty) {
      final layouts = container['media_layouts'];
      if (layouts is List) {
        for (final layout in layouts.whereType<Map>()) {
          if (layout['type']?.toString() == 'banner') {
            considerUrl(layout['image']?.toString());
          }
        }
      }
    }

    return (videos: videos, widescreenImages: images);
  }

  // ---------------- 2. Steam Store Public API ----------------

  static Future<_SteamResult?> _querySteamStore(
    String title, {
    required bool wantFanart,
    required bool wantWheel,
    required bool wantScreenshot,
  }) async {
    final searchUri = Uri.https(steamStoreHost, '/api/storesearch/', {
      'term': title,
      'l': 'english',
      'cc': 'US',
    });
    final resp = await _get(searchUri);
    if (resp.statusCode != 200) return null;

    final decoded = jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
    final items = decoded is Map ? decoded['items'] : null;
    if (items is! List || items.isEmpty) return null;

    final wantedKey = NintendoEshopCatalogue.sameTitleKey(title);
    int? matchedAppId;
    for (final item in items.whereType<Map>()) {
      final name = item['name']?.toString() ?? '';
      if (NintendoEshopCatalogue.sameTitleKey(name) != wantedKey) continue;
      final id = int.tryParse(item['id']?.toString() ?? '');
      if (id != null && id > 0) {
        matchedAppId = id;
        break;
      }
    }
    if (matchedAppId == null) return null;

    String? fanartUrl;
    String? wheelUrl;
    String? screenshotUrl;

    if (wantFanart) {
      final heroCandidate =
          'https://$steamAssetsHost/store_item_assets/steam/apps/$matchedAppId/library_hero.jpg';
      if (await _exists(heroCandidate)) {
        fanartUrl = heroCandidate;
      }
    }

    if (wantWheel) {
      final logoCandidate =
          'https://$steamAssetsHost/store_item_assets/steam/apps/$matchedAppId/logo.png';
      if (await _exists(logoCandidate)) {
        wheelUrl = logoCandidate;
      }
    }

    final needAppDetails =
        (wantFanart && fanartUrl == null) || wantScreenshot;
    if (needAppDetails) {
      final detailsUri = Uri.https(steamStoreHost, '/api/appdetails', {
        'appids': '$matchedAppId',
        'l': 'english',
      });
      final detailsResp = await _get(detailsUri);
      if (detailsResp.statusCode == 200) {
        final dJson = jsonDecode(utf8.decode(detailsResp.bodyBytes, allowMalformed: true));
        final entry = dJson is Map ? dJson['$matchedAppId'] : null;
        if (entry is Map && entry['success'] == true && entry['data'] is Map) {
          final data = entry['data'] as Map;
          final type = data['type']?.toString().toLowerCase() ?? 'game';
          if (type == 'game') {
            if (wantFanart && fanartUrl == null) {
              final bgRaw = data['background_raw']?.toString().trim() ?? '';
              final bgUri = Uri.tryParse(bgRaw);
              if (bgUri != null && isDirectMediaUri(bgUri)) {
                fanartUrl = bgRaw;
              }
            }
            if (wantScreenshot) {
              final shots = data['screenshots'];
              if (shots is List && shots.isNotEmpty) {
                final first = shots.first;
                if (first is Map) {
                  final rawShot =
                      (first['path_full'] ?? first['path_thumbnail'])?.toString().trim() ?? '';
                  final shotUri = Uri.tryParse(rawShot);
                  if (shotUri != null && isDirectMediaUri(shotUri)) {
                    screenshotUrl = rawShot;
                  }
                }
              }
            }
          }
        }
      }
    }

    if (fanartUrl == null && wheelUrl == null && screenshotUrl == null) {
      return null;
    }
    return _SteamResult(
      fanartUrl: fanartUrl,
      wheelUrl: wheelUrl,
      screenshotUrl: screenshotUrl,
    );
  }

  // ---------------- 3. Libretro Thumbnails (PS Vita) ----------------

  static final RegExp _hrefPngRe = RegExp(
    r'href="([^"]+\.png)"',
    caseSensitive: false,
  );

  static Future<String?> _queryLibretroThumbnail(
    String title, {
    required String folder,
    required String language,
  }) async {
    final index = await (_libretroIndexes[folder] ??= _loadLibretroIndex(folder));
    if (index.isEmpty) return null;

    final wantedKey = NintendoEshopCatalogue.sameTitleKey(title);
    final matches = index[wantedKey];
    if (matches == null || matches.isEmpty) return null;

    final preferredRegions = _preferredLibretroRegionTokens(language);
    _LibretroEntry? best;
    var bestScore = -1;
    for (final entry in matches) {
      final score = _scoreLibretroRegion(entry.decodedName, preferredRegions);
      if (score > bestScore) {
        bestScore = score;
        best = entry;
      }
    }
    if (best == null) return null;
    return 'https://$libretroHost/Sony%20-%20PlayStation%20Vita/$folder/${best.href}';
  }

  static Future<Map<String, List<_LibretroEntry>>> _loadLibretroIndex(
    String folder,
  ) async {
    final uri = Uri.https(
      libretroHost,
      '/Sony - PlayStation Vita/$folder/',
    );
    final resp = await _get(uri);
    if (resp.statusCode != 200) {
      // Allow a retry on next call if the CDN temporarily failed.
      unawaited(Future.microtask(() => _libretroIndexes.remove(folder)));
      return const {};
    }
    final html = utf8.decode(resp.bodyBytes, allowMalformed: true);
    final index = <String, List<_LibretroEntry>>{};
    for (final m in _hrefPngRe.allMatches(html)) {
      final href = m.group(1)!;
      if (href.contains('/') || href.startsWith('.')) continue;
      String decoded;
      try {
        decoded = Uri.decodeComponent(href);
      } catch (_) {
        decoded = href;
      }
      final bare = _bareLibretroName(decoded);
      final key = NintendoEshopCatalogue.sameTitleKey(bare);
      if (key.isEmpty) continue;
      index.putIfAbsent(key, () => <_LibretroEntry>[]).add(
            _LibretroEntry(href: href, decodedName: decoded),
          );
    }
    return index;
  }

  static String _bareLibretroName(String filename) {
    var name = filename;
    if (name.toLowerCase().endsWith('.png')) {
      name = name.substring(0, name.length - 4);
    }
    // Strip trailing No-Intro region/language tags `(USA) (En,Fr)`.
    name = name.replaceAll(RegExp(r'\s*\([^)]*\)|\s*\[[^\]]*\]'), ' ');
    // Libretro replaces ':' and '/' with '_' in filenames.
    name = name.replaceAll('_', ' ');
    return name.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static List<String> _preferredLibretroRegionTokens(String language) =>
      switch (language) {
        'fr' => const ['(france)', '(europe)', '(world)', '(usa)', '(japan)'],
        'de' => const ['(germany)', '(europe)', '(world)', '(usa)', '(japan)'],
        'es' => const ['(spain)', '(europe)', '(world)', '(usa)', '(japan)'],
        'it' => const ['(italy)', '(europe)', '(world)', '(usa)', '(japan)'],
        'ja' || 'jp' => const ['(japan)', '(asia)', '(world)', '(usa)', '(europe)'],
        _ => const ['(usa)', '(world)', '(europe)', '(japan)'],
      };

  static int _scoreLibretroRegion(String name, List<String> preferred) {
    final lower = name.toLowerCase();
    for (var i = 0; i < preferred.length; i++) {
      if (lower.contains(preferred[i])) {
        return (preferred.length - i) * 10;
      }
    }
    return 1;
  }

  // ---------------- 4. Internet Archive (Official Trailers) ----------------

  static final RegExp _archivePositiveKeywordRe = RegExp(
    r'\b(trailer|gameplay|teaser|preview|promo|commercial|e3|tgs|gamescom|'
    r'launch|announcement|official|debut|tv\s*spot)\b',
    caseSensitive: false,
  );

  static final RegExp _archiveNegativeKeywordRe = RegExp(
    r'\b(walkthrough|longplay|review|podcast|glitch|guide|farming|unboxing|'
    r'soundtrack|ost|reaction|commentary|how\s+to|quick\s+look|let.?s\s+play|'
    r'playthrough|part\s*\d+|episode|comparison|versus|vs\.?|interview|'
    r'developer\s+diary|making\s+of|behind\s+the\s+scenes|speedrun|'
    r'troph(?:y|ies)|ending|final\s+boss|boss\s+fight|cutscenes?|'
    r'hands\s*-?\s*on|impressions)\b',
    caseSensitive: false,
  );

  static final RegExp _archiveOtherPlatformRe = RegExp(
    r'\b(ps4|ps5|playstation\s*4|playstation\s*5|switch|wii\s*u?|xbox|'
    r'3ds|nintendo|android|iphone|ipad|ios|steam\s*deck)\b',
    caseSensitive: false,
  );

  static final RegExp _archiveVitaMentionRe = RegExp(
    r'\b(vita|ps\s*vita|psvita|ngp|ps3|playstation\s*3)\b',
    caseSensitive: false,
  );

  /// Strict predicate deciding whether an Internet Archive movie item [itemTitle]
  /// is an authentic short trailer/preview of [gameTitle] for PS Vita.
  @visibleForTesting
  static bool isValidArchiveTrailerMatch(String itemTitle, String gameTitle) {
    if (itemTitle.trim().isEmpty || gameTitle.trim().isEmpty) return false;
    if (!_archivePositiveKeywordRe.hasMatch(itemTitle)) return false;
    if (_archiveNegativeKeywordRe.hasMatch(itemTitle)) return false;

    if (_archiveOtherPlatformRe.hasMatch(itemTitle) &&
        !_archiveVitaMentionRe.hasMatch(itemTitle)) {
      return false;
    }

    final gameTokens = _normalizedWordTokens(gameTitle);
    final itemTokens = _normalizedWordTokens(itemTitle);
    if (gameTokens.isEmpty || itemTokens.isEmpty) return false;

    // Require the exact contiguous sequence of game tokens inside itemTokens,
    // so "Dungeon Hunter 4" never matches "Dungeon Hunter Alliance".
    final matchIndex = _findSubsequence(itemTokens, gameTokens);
    if (matchIndex < 0) return false;

    // Sequel guard: reject if immediately followed by a standalone sequel
    // number ("Gravity Rush 2", "Soul Sacrifice 2") unless part of gameTitle.
    final nextIdx = matchIndex + gameTokens.length;
    if (nextIdx < itemTokens.length) {
      final nextToken = itemTokens[nextIdx];
      if (RegExp(r'^[2-9]$|^1[0-9]$').hasMatch(nextToken)) {
        return false;
      }
      if (const {'remastered', 'unfolded', 'delta', 'reload', 'royal'}.contains(nextToken) &&
          !gameTokens.contains(nextToken)) {
        return false;
      }
    }

    return true;
  }

  static Future<String?> _queryArchiveTrailer(String title) async {
    final tokens = _normalizedWordTokens(title);
    if (tokens.isEmpty) return null;

    // Require every significant title token in the Archive title field.
    final titleClause = tokens.map((t) => '"${t.replaceAll('"', '')}"').join(' AND ');
    final query =
        'title:($titleClause) AND mediatype:movies AND '
        '(trailer OR gameplay OR teaser OR preview OR promo OR commercial OR e3 OR tgs OR gamescom)';

    final searchUri = Uri.https(archiveHost, '/advancedsearch.php', {
      'q': query,
      'fl[]': ['identifier', 'title', 'item_size'],
      'rows': '10',
      'output': 'json',
    });
    final resp = await _get(searchUri);
    if (resp.statusCode != 200) return null;

    final decoded = jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
    final docs = (decoded is Map ? decoded['response'] : null) is Map
        ? decoded['response']['docs']
        : null;
    if (docs is! List || docs.isEmpty) return null;

    final candidates = <({String id, String title, int score})>[];
    for (final doc in docs.whereType<Map>()) {
      final id = doc['identifier']?.toString().trim() ?? '';
      final itemTitle = doc['title']?.toString() ?? '';
      if (id.isEmpty || !isValidArchiveTrailerMatch(itemTitle, title)) continue;

      final lower = itemTitle.toLowerCase();
      var score = 0;
      if (_archiveVitaMentionRe.hasMatch(itemTitle)) score += 100;
      if (lower.contains('trailer')) score += 50;
      if (lower.contains('gameplay')) score += 30;
      if (lower.contains('official') || lower.contains('e3') || lower.contains('tgs')) {
        score += 20;
      }
      final itemSize = int.tryParse(doc['item_size']?.toString() ?? '');
      if (itemSize != null && itemSize > 0 && itemSize <= 80 * 1024 * 1024) {
        score += 15;
      }
      candidates.add((id: id, title: itemTitle, score: score));
    }

    if (candidates.isEmpty) return null;
    candidates.sort((a, b) => b.score.compareTo(a.score));

    for (final cand in candidates.take(3)) {
      final mp4Url = await _pickArchiveMp4(cand.id);
      if (mp4Url != null) return mp4Url;
    }
    return null;
  }

  static Future<String?> _pickArchiveMp4(String identifier) async {
    final metaUri = Uri.https(
      archiveHost,
      '/metadata/${Uri.encodeComponent(identifier)}',
    );
    final resp = await _get(metaUri);
    if (resp.statusCode != 200) return null;

    final decoded = jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
    final files = decoded is Map ? decoded['files'] : null;
    if (files is! List) return null;

    String? bestName;
    var bestScore = -1;
    for (final f in files.whereType<Map>()) {
      final name = f['name']?.toString() ?? '';
      if (!name.toLowerCase().endsWith('.mp4')) continue;
      final size = int.tryParse(f['size']?.toString() ?? '') ?? 0;
      if (size < minArchiveVideoBytes || size > maxVideoBytes) continue;

      final lengthRaw = f['length']?.toString();
      if (lengthRaw != null && lengthRaw.isNotEmpty) {
        final seconds = _parseArchiveDuration(lengthRaw);
        if (seconds != null &&
            (seconds < minArchiveVideoSeconds || seconds > maxArchiveVideoSeconds)) {
          continue;
        }
      }

      final format = f['format']?.toString().toLowerCase() ?? '';
      var score = 0;
      if (format.contains('h.264') || format.contains('h264')) {
        score += 100;
      } else if (format.contains('mpeg4')) {
        score += 60;
      }
      // Prefer compact, crisp previews (2-20 MB) for fast iPhone downloads.
      if (size <= 20 * 1024 * 1024) score += 25;
      final width = int.tryParse(f['width']?.toString() ?? '') ?? 0;
      if (width >= 640 && width <= 1280) score += 20;

      if (score > bestScore) {
        bestScore = score;
        bestName = name;
      }
    }

    if (bestName == null) return null;
    return 'https://$archiveHost/download/${Uri.encodeComponent(identifier)}/${Uri.encodeComponent(bestName)}';
  }

  static double? _parseArchiveDuration(String raw) {
    final direct = double.tryParse(raw.trim());
    if (direct != null) return direct;
    // Handle HH:MM:SS or MM:SS formats occasionally returned by IA metadata.
    final parts = raw.trim().split(':');
    if (parts.length == 2 || parts.length == 3) {
      final nums = parts.map(double.tryParse).toList();
      if (nums.any((n) => n == null)) return null;
      if (nums.length == 2) return nums[0]! * 60 + nums[1]!;
      return nums[0]! * 3600 + nums[1]! * 60 + nums[2]!;
    }
    return null;
  }

  // ---------------- Title & Text Utilities ----------------

  /// Removes extensions and bracketed/parenthesized region or Title ID tags
  /// from a ROM/stub name: `Dungeon Hunter Alliance [PCSE00001].psvita` ->
  /// `Dungeon Hunter Alliance`.
  static String cleanSearchTitle(String raw) {
    var t = raw.trim();
    t = t.replaceAll(RegExp(r'\.(psvita|vpk|zip|pkg)$', caseSensitive: false), '');
    t = t.replaceAll(RegExp(r'\[[^\]]*\]|\([^)]*\)'), ' ');
    t = t.replaceAll(RegExp(r'[™®©]'), '');
    return t.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static List<String> _normalizedWordTokens(String input) {
    var t = input.toLowerCase();
    t = t.replaceAll(RegExp(r'[™®©]'), '');
    t = _stripAccents(t);
    t = t.replaceAll('&', ' and ');
    t = t.replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ').trim();
    const romans = {
      'ii': '2',
      'iii': '3',
      'iv': '4',
      'v': '5',
      'vi': '6',
      'vii': '7',
      'viii': '8',
      'ix': '9',
      'x': '10',
    };
    return t
        .split(' ')
        .where((w) => w.isNotEmpty)
        .map((w) => romans[w] ?? w)
        .toList();
  }

  static int _findSubsequence(List<String> haystack, List<String> needle) {
    if (needle.isEmpty || needle.length > haystack.length) return -1;
    for (var i = 0; i <= haystack.length - needle.length; i++) {
      var match = true;
      for (var j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) {
          match = false;
          break;
        }
      }
      if (match) return i;
    }
    return -1;
  }

  static String _stripAccents(String s) {
    const from = 'àáâãäåçèéêëìíîïñòóôõöùúûüýÿœæ';
    const to = 'aaaaaaceeeeiiiinooooouuuuyyoa';
    final out = StringBuffer();
    for (final rune in s.runes) {
      final c = String.fromCharCode(rune);
      final i = from.indexOf(c);
      out.write(i < 0 ? c : to[i]);
    }
    return out.toString();
  }

  static String _normalizeLang(String? raw) {
    final l = (raw ?? 'en').trim().toLowerCase();
    if (l.startsWith('fr')) return 'fr';
    if (l.startsWith('de')) return 'de';
    if (l.startsWith('es')) return 'es';
    if (l.startsWith('it')) return 'it';
    if (l.startsWith('pt')) return 'pt';
    if (l.startsWith('ja') || l == 'jp') return 'ja';
    return 'en';
  }

  static String _formatOfUrl(String url) {
    final ext = url.split('?').first.split('.').last.toLowerCase();
    return const {'jpg', 'jpeg', 'png', 'webp'}.contains(ext)
        ? (ext == 'jpeg' ? 'jpg' : ext)
        : 'jpg';
  }

  static String? _cleanText(String? value) {
    final t = value?.replaceAll(RegExp(r'[™®©]'), '').replaceAll(RegExp(r'\s+'), ' ').trim() ?? '';
    return t.isEmpty ? null : t;
  }

  static String? _stripHtml(String? html) {
    if (html == null || html.trim().isEmpty) return null;
    var text = html
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</p>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>');
    text = text.replaceAll(RegExp(r'[ \t]+'), ' ').replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
    return text.isEmpty ? null : text;
  }

  static String? _parseIsoDate(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final datePart = raw.trim().split('T').first;
    return RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(datePart) ? datePart : null;
  }

  // ---------------- Network Helpers ----------------

  static Future<http.Response> _get(Uri uri) async {
    await _wait();
    final client = clientOverride ?? http.Client();
    try {
      return await client
          .get(uri, headers: const {'User-Agent': _userAgent})
          .timeout(const Duration(seconds: 15));
    } finally {
      if (clientOverride == null) client.close();
    }
  }

  static Future<bool> _exists(String url) async {
    await _wait();
    final client = clientOverride ?? http.Client();
    try {
      final response = await client
          .head(Uri.parse(url), headers: const {'User-Agent': _userAgent})
          .timeout(const Duration(seconds: 10));
      return response.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      if (clientOverride == null) client.close();
    }
  }

  static Future<void> _wait() {
    final previous = _turn;
    final mine = previous.then((_) => Future<void>.delayed(interval));
    _turn = mine;
    return previous;
  }
}

class _PsnResult {
  const _PsnResult({
    this.title,
    this.synopsis,
    this.publisher,
    this.releaseDate,
    this.videoUrl,
    this.fanartUrl,
    this.screenshotUrl,
    required this.region,
  });

  final String? title;
  final String? synopsis;
  final String? publisher;
  final String? releaseDate;
  final String? videoUrl;
  final String? fanartUrl;
  final String? screenshotUrl;
  final String region;

  Map<String, dynamic> toMetadataMap(String language) => {
        if (title != null)
          'noms': [
            {'region': 'wor', 'text': title!},
          ],
        if (synopsis != null)
          'synopsis': [
            {'langue': language == 'ja' ? 'jp' : language, 'text': synopsis!},
          ],
        if (releaseDate != null)
          'dates': [
            {'region': region, 'text': releaseDate!},
          ],
        if (publisher != null) 'editeur': {'text': publisher!},
      };
}

class _SteamResult {
  const _SteamResult({
    this.fanartUrl,
    this.wheelUrl,
    this.screenshotUrl,
  });

  final String? fanartUrl;
  final String? wheelUrl;
  final String? screenshotUrl;
}

class _LibretroEntry {
  const _LibretroEntry({required this.href, required this.decodedName});

  final String href;
  final String decodedName;
}
