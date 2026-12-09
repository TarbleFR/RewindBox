import 'package:neostation/models/database_game_model.dart';

/// Pure search / filter logic backing the library-wide [SearchScreen].
///
/// Kept free of Flutter and widget state so it can be unit-tested directly:
/// the screen owns presentation and gamepad focus, these functions own the
/// in-memory matching, sorting and option-derivation rules.

/// A stored rating as the 0..10 score the UI shows. Ratings are held on
/// ScreenScraper's 0..20 scale and displayed out of 10 across the app.
double searchRatingScore(double rating) => rating / 2;

/// The whole 1..10 score a game is filed under, or null when it is unrated.
///
/// The rating filter offers plain scores rather than "4+" thresholds, so each
/// game belongs to exactly one of them — the same one-value-per-game shape the
/// platform and genre filters have.
int? searchRatingBucket(double? rating) {
  if (rating == null || rating <= 0) return null;
  return searchRatingScore(rating).round().clamp(1, 10);
}

/// Keys identifying a filter dimension, shared by the criteria, the facet sets
/// and the screen's chip row.
const String kFilterPlatform = 'platform';
const String kFilterDeveloper = 'developer';
const String kFilterGenre = 'genre';
const String kFilterYear = 'year';
const String kFilterRating = 'rating';

/// Active filter selection. A null field means "Any" for that dimension.
class SearchCriteria {
  const SearchCriteria({
    this.query = '',
    this.platform,
    this.developer,
    this.genre,
    this.year,
    this.rating,
  });

  final String query;
  final String? platform;
  final String? developer;
  final String? genre;
  final String? year;

  /// Whole 1..10 score to match exactly (null == Any); see [searchRatingBucket].
  final int? rating;

  /// This selection with [dimension] reset to "Any".
  ///
  /// Facets are derived per dimension from everything *except* that dimension,
  /// so a filter's own choice never narrows the options it offers.
  SearchCriteria without(String dimension) => SearchCriteria(
    query: query,
    platform: dimension == kFilterPlatform ? null : platform,
    developer: dimension == kFilterDeveloper ? null : developer,
    genre: dimension == kFilterGenre ? null : genre,
    year: dimension == kFilterYear ? null : year,
    rating: dimension == kFilterRating ? null : rating,
  );

  /// The active value for a string-valued [dimension] (null == Any).
  String? valueOf(String dimension) => switch (dimension) {
    kFilterPlatform => platform,
    kFilterDeveloper => developer,
    kFilterGenre => genre,
    kFilterYear => year,
    _ => null,
  };
}

final RegExp _yearRegex = RegExp(r'(\d{4})');

/// Extracts a 4-digit year from a raw year / ISO release-date string.
String? searchYearOf(DatabaseGameModel g) {
  final raw = g.year?.trim();
  if (raw == null || raw.isEmpty) return null;
  final m = _yearRegex.firstMatch(raw);
  return m?.group(1);
}

List<String> _sortCaseInsensitive(Iterable<String> values) {
  final keyed = [for (final v in values) (value: v, lower: v.toLowerCase())];
  keyed.sort((a, b) => a.lower.compareTo(b.lower));
  return [for (final entry in keyed) entry.value];
}

/// Distinct, case-insensitively sorted, non-empty values produced by [pick].
List<String> distinctOptions(
  Iterable<DatabaseGameModel> games,
  String? Function(DatabaseGameModel) pick,
) {
  final set = <String>{};
  for (final g in games) {
    final v = pick(g)?.trim();
    if (v != null && v.isNotEmpty) set.add(v);
  }
  return _sortCaseInsensitive(set);
}

/// Distinct 4-digit years present in [games], sorted newest first.
List<String> distinctYears(Iterable<DatabaseGameModel> games) {
  final set = <String>{};
  for (final g in games) {
    final y = searchYearOf(g);
    if (y != null) set.add(y);
  }
  return set.toList()..sort((a, b) => b.compareTo(a));
}

/// Whether [g] satisfies every dimension of [criteria].
bool matchesCriteria(DatabaseGameModel g, SearchCriteria criteria) {
  final query = criteria.query.trim().toLowerCase();
  if (query.isNotEmpty) {
    final name = (g.realName ?? g.filename).toLowerCase();
    if (!name.contains(query)) return false;
  }
  if (criteria.platform != null && g.systemRealName != criteria.platform) {
    return false;
  }
  if (criteria.developer != null &&
      (g.developer?.trim() ?? '') != criteria.developer) {
    return false;
  }
  if (criteria.genre != null && (g.genre?.trim() ?? '') != criteria.genre) {
    return false;
  }
  if (criteria.year != null && searchYearOf(g) != criteria.year) return false;
  if (criteria.rating != null &&
      searchRatingBucket(g.rating) != criteria.rating) {
    return false;
  }
  return true;
}

/// Applies [criteria] to [games] and returns the matches sorted by display
/// name (realName, falling back to filename), case-insensitively.
List<DatabaseGameModel> filterAndSortGames(
  Iterable<DatabaseGameModel> games,
  SearchCriteria criteria,
) {
  final query = criteria.query.trim().toLowerCase();
  final hasQuery = query.isNotEmpty;
  final platform = criteria.platform;
  final developer = criteria.developer;
  final genre = criteria.genre;
  final year = criteria.year;
  final rating = criteria.rating;

  final keyed = <({DatabaseGameModel game, String lowerName})>[];
  for (final g in games) {
    if (platform != null && g.systemRealName != platform) continue;
    if (developer != null && (g.developer?.trim() ?? '') != developer) continue;
    if (genre != null && (g.genre?.trim() ?? '') != genre) continue;
    if (year != null && searchYearOf(g) != year) continue;
    if (rating != null && searchRatingBucket(g.rating) != rating) continue;
    final lowerName = (g.realName ?? g.filename).toLowerCase();
    if (hasQuery && !lowerName.contains(query)) continue;
    keyed.add((game: g, lowerName: lowerName));
  }
  keyed.sort((a, b) => a.lowerName.compareTo(b.lowerName));
  return [for (final entry in keyed) entry.game];
}

/// The option sets offered by the filter chips for a given selection.
///
/// Each list is derived from the games that match every *other* dimension, so
/// the filters only ever offer values that can actually narrow the current
/// results — searching "Sonic" leaves no NES entry in the platform picker.
class SearchFacets {
  const SearchFacets({
    this.platforms = const [],
    this.developers = const [],
    this.genres = const [],
    this.years = const [],
    this.ratings = const [],
  });

  final List<String> platforms;
  final List<String> developers;
  final List<String> genres;
  final List<String> years;

  /// Whole 1..10 scores at least one candidate game is filed under, ascending.
  final List<int> ratings;

  static const SearchFacets empty = SearchFacets();

  /// String options for a dimension ([kFilterRating] has its own list).
  List<String> optionsFor(String dimension) => switch (dimension) {
    kFilterPlatform => platforms,
    kFilterDeveloper => developers,
    kFilterGenre => genres,
    kFilterYear => years,
    _ => const [],
  };
}

/// Derives the per-dimension filter options available under [criteria] in a
/// single pass over [games] (instead of five independent full-library scans).
SearchFacets computeFacets(
  Iterable<DatabaseGameModel> games,
  SearchCriteria criteria,
) {
  final query = criteria.query.trim().toLowerCase();
  final hasQuery = query.isNotEmpty;
  final reqPlatform = criteria.platform;
  final reqDeveloper = criteria.developer;
  final reqGenre = criteria.genre;
  final reqYear = criteria.year;
  final reqRating = criteria.rating;

  final platforms = <String>{};
  final developers = <String>{};
  final genres = <String>{};
  final years = <String>{};
  final ratings = <int>{};

  for (final g in games) {
    if (hasQuery) {
      final lowerName = (g.realName ?? g.filename).toLowerCase();
      if (!lowerName.contains(query)) continue;
    }

    final gPlatform = g.systemRealName;
    final gPlatformTrim = gPlatform?.trim();
    final gDeveloper = g.developer?.trim();
    final gGenre = g.genre?.trim();
    final gYear = searchYearOf(g);
    final gRating = searchRatingBucket(g.rating);

    final okPlatform = reqPlatform == null || gPlatform == reqPlatform;
    final okDeveloper =
        reqDeveloper == null || (gDeveloper ?? '') == reqDeveloper;
    final okGenre = reqGenre == null || (gGenre ?? '') == reqGenre;
    final okYear = reqYear == null || gYear == reqYear;
    final okRating = reqRating == null || gRating == reqRating;

    final mismatches =
        (okPlatform ? 0 : 1) +
        (okDeveloper ? 0 : 1) +
        (okGenre ? 0 : 1) +
        (okYear ? 0 : 1) +
        (okRating ? 0 : 1);

    if (mismatches >= 2) continue;

    if (mismatches == 0) {
      if (gPlatformTrim != null && gPlatformTrim.isNotEmpty) {
        platforms.add(gPlatformTrim);
      }
      if (gDeveloper != null && gDeveloper.isNotEmpty) {
        developers.add(gDeveloper);
      }
      if (gGenre != null && gGenre.isNotEmpty) {
        genres.add(gGenre);
      }
      if (gYear != null) {
        years.add(gYear);
      }
      if (gRating != null) {
        ratings.add(gRating);
      }
    } else {
      // Exactly one dimension failed: this game is a valid candidate only for
      // that single failed dimension (matches every *other* dimension).
      if (!okPlatform) {
        if (gPlatformTrim != null && gPlatformTrim.isNotEmpty) {
          platforms.add(gPlatformTrim);
        }
      } else if (!okDeveloper) {
        if (gDeveloper != null && gDeveloper.isNotEmpty) {
          developers.add(gDeveloper);
        }
      } else if (!okGenre) {
        if (gGenre != null && gGenre.isNotEmpty) {
          genres.add(gGenre);
        }
      } else if (!okYear) {
        if (gYear != null) {
          years.add(gYear);
        }
      } else {
        if (gRating != null) {
          ratings.add(gRating);
        }
      }
    }
  }

  if (reqPlatform != null) platforms.add(reqPlatform);
  if (reqDeveloper != null) developers.add(reqDeveloper);
  if (reqGenre != null) genres.add(reqGenre);
  if (reqYear != null) years.add(reqYear);
  if (reqRating != null) ratings.add(reqRating);

  final sortedYears = years.toList()..sort((a, b) => b.compareTo(a));
  final sortedRatings = ratings.toList()..sort();

  return SearchFacets(
    platforms: _sortCaseInsensitive(platforms),
    developers: _sortCaseInsensitive(developers),
    genres: _sortCaseInsensitive(genres),
    years: sortedYears,
    ratings: sortedRatings,
  );
}

/// Cycles through [options] with an "Any" (null) slot at the head, moving by
/// [delta] with wraparound. Returns the newly selected value (null == Any).
T? cycleFilterValue<T>(List<T> options, T? current, int delta) {
  final len = options.length + 1;
  final currentIdx = current == null ? 0 : options.indexOf(current) + 1;
  var next = (currentIdx + delta) % len;
  if (next < 0) next += len;
  return next == 0 ? null : options[next - 1];
}
