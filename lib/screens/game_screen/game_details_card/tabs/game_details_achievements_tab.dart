import 'package:neostation/widgets/translated_achievement_text.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/l10n/ra_recognition_locale.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/themes/corner_radii.dart';
import '../../../../models/retro_achievements_game_info.dart';
import '../../../../services/retro_achievements_identity.dart';
import 'ra_identity_note.dart';

enum _AchievementFilter { all, locked, unlocked }

/// An overlay component that renders RetroAchievements progress, stats, and a navigable grid.
///
/// Handles heuristic sorting (unlocked first), percentage calculation, and
/// bidirectional gamepad navigation for trophy exploration.
class GameDetailsAchievementsTab extends StatefulWidget {
  final GameInfoAndUserProgress? gameInfo;
  final bool isLoading;
  final VoidCallback onRefresh;
  final double topOffset;
  final double bottomOffset;
  final double leftOffset;
  final double rightOffset;
  final Widget? headerAction;

  /// How the game was identified (recognized file, title-only match, or not
  /// recognized): shown with the achievements or in place of them.
  final RetroAchievementsIdentity? identity;

  /// Optional personal Web API key used by the accepted-hashes dialog.
  final String? apiKey;

  /// Optional callback opening the manual RetroAchievements game picker.
  final VoidCallback? onPickManualMatch;

  /// Optional callback expanding this tab into a fullscreen achievements dialog.
  final VoidCallback? onExpand;

  const GameDetailsAchievementsTab({
    super.key,
    this.gameInfo,
    this.identity,
    this.apiKey,
    this.onPickManualMatch,
    this.onExpand,
    required this.isLoading,
    required this.onRefresh,
    this.topOffset = 55.0,
    this.bottomOffset = 78.0,
    this.leftOffset = 12.0,
    this.rightOffset = 12.0,
    this.headerAction,
  });

  @override
  State<GameDetailsAchievementsTab> createState() =>
      GameDetailsAchievementsTabState();
}

class GameDetailsAchievementsTabState
    extends State<GameDetailsAchievementsTab> {
  int _selectedAchievementIndex = 0;
  _AchievementFilter _filter = _AchievementFilter.all;
  final Map<int, GlobalKey> _achievementKeys = {};
  final ScrollController _scrollController = ScrollController();

  @override
  void didUpdateWidget(covariant GameDetailsAchievementsTab oldWidget) {
    super.didUpdateWidget(oldWidget);

    // The same achievements tab State is reused while the user moves through a
    // playlist. Keeping the previous game's selected badge/scroll position can
    // leave the new game with a stale selection or an apparently shifted grid.
    // Reset the visual state whenever the hydrated achievement payload changes.
    if (!identical(oldWidget.gameInfo, widget.gameInfo)) {
      _selectedAchievementIndex = 0;
      _achievementKeys.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) return;
        _scrollController.jumpTo(0);
      });
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  /// Lazily retrieves or creates a GlobalKey for an achievement item to enable 'ensureVisible' logic.
  GlobalKey _getAchievementKey(int index) {
    return _achievementKeys.putIfAbsent(index, () => GlobalKey());
  }

  /// Sorts achievements by unlock status (priority) and then by original display order.
  List<Achievement> _getSortedAchievements() {
    if (widget.gameInfo == null) return [];
    final achievements = widget.gameInfo!.achievements.values.toList();
    achievements.sort((Achievement a, Achievement b) {
      final aUnlocked = a.dateEarned != null && a.dateEarned!.isNotEmpty;
      final bUnlocked = b.dateEarned != null && b.dateEarned!.isNotEmpty;

      // Secondary-sort unlocked achievements to the top of the grid.
      if (aUnlocked != bUnlocked) {
        return aUnlocked ? -1 : 1;
      }
      return a.displayOrder.compareTo(b.displayOrder);
    });
    return achievements;
  }

  List<Achievement> _getFilteredAchievements() {
    final all = _getSortedAchievements();
    switch (_filter) {
      case _AchievementFilter.all:
        return all;
      case _AchievementFilter.locked:
        return all
            .where((a) => a.dateEarned == null || a.dateEarned!.isEmpty)
            .toList(growable: false);
      case _AchievementFilter.unlocked:
        return all
            .where((a) => a.dateEarned != null && a.dateEarned!.isNotEmpty)
            .toList(growable: false);
    }
  }

  /// Cycles filter between All, To unlock, and Unlocked (also callable via gamepad X).
  void cycleFilter() {
    setState(() {
      _filter = _AchievementFilter.values[
          (_filter.index + 1) % _AchievementFilter.values.length];
      _selectedAchievementIndex = 0;
      _achievementKeys.clear();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scrollController.hasClients) {
        _scrollController.jumpTo(0);
      }
    });
  }

  /// Ensures the currently focused achievement is scrolled into the viewport,
  /// including lazy offscreen rows not yet built by [GridView.builder].
  void _scrollToSelectedAchievement() {
    final key = _achievementKeys[_selectedAchievementIndex];
    if (key?.currentContext != null) {
      Scrollable.ensureVisible(
        key!.currentContext!,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
        alignment: 0.5,
      );
      return;
    }
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    final viewportWidth = position.viewportDimension;
    final totalCount = _getFilteredAchievements().length;
    final totalRows = (totalCount / 6).ceil();
    if (totalRows <= 1 || position.maxScrollExtent <= 0) return;
    final targetRow = _selectedAchievementIndex ~/ 6;
    final approxContent = position.maxScrollExtent + viewportWidth;
    final rowExtent = approxContent / totalRows;
    final targetOffset = (targetRow * rowExtent - viewportWidth * 0.35)
        .clamp(0.0, position.maxScrollExtent);
    _scrollController.animateTo(
      targetOffset,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  /// Gamepad navigation delegate: Move focus up by one grid row (6 items).
  void moveUp() {
    final achievements = _getFilteredAchievements();
    final count = achievements.length;
    if (count == 0) return;
    setState(() {
      if (_selectedAchievementIndex >= 6) {
        _selectedAchievementIndex -= 6;
      }
    });
    _scrollToSelectedAchievement();
  }

  /// Gamepad navigation delegate: Move focus down by one grid row (6 items).
  void moveDown() {
    final achievements = _getFilteredAchievements();
    final count = achievements.length;
    if (count == 0) return;
    setState(() {
      if (_selectedAchievementIndex + 6 < count) {
        _selectedAchievementIndex += 6;
      }
    });
    _scrollToSelectedAchievement();
  }

  /// Gamepad navigation delegate: Move focus left by one item.
  void moveLeft() {
    final achievements = _getFilteredAchievements();
    final count = achievements.length;
    if (count == 0) return;
    setState(() {
      _selectedAchievementIndex =
          (_selectedAchievementIndex - 1 + count) % count;
    });
    _scrollToSelectedAchievement();
  }

  /// Gamepad navigation delegate: Move focus right by one item.
  void moveRight() {
    final achievements = _getFilteredAchievements();
    final count = achievements.length;
    if (count == 0) return;
    setState(() {
      _selectedAchievementIndex = (_selectedAchievementIndex + 1) % count;
    });
    _scrollToSelectedAchievement();
  }

  /// Action trigger delegate: Currently unused for achievements (selection is purely visual).
  void trigger() {}

  @override
  Widget build(BuildContext context) {
    final radii = Theme.of(context).extension<CornerRadii>() ?? CornerRadii.m();

    // Scenario 1: Metadata is being fetched.
    if (widget.gameInfo == null) {
      if (widget.isLoading) {
        return Positioned(
          left: widget.leftOffset.r,
          right: widget.rightOffset.r,
          top: widget.topOffset.r,
          bottom: widget.bottomOffset.r,
          child: Container(
            decoration: BoxDecoration(
              color: Theme.of(
                context,
              ).colorScheme.surface.withValues(alpha: 0.9),
              borderRadius: radii.radiusExternal,
              border: Border.all(
                color: Theme.of(context).colorScheme.outline,
                width: 1.r,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.25),
                  blurRadius: 2.r,
                  offset: Offset(2.0.r, 2.0.r),
                ),
              ],
            ),
            clipBehavior: Clip.antiAlias,
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(),
                  SizedBox(height: 16.r),
                  Text(
                    AppLocale.loadingAchievements.getString(context),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurface,
                      fontSize: 12.r,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      }

      // Scenario 2: Data is missing or system is unsupported.
      return Positioned(
        left: widget.leftOffset.r,
        right: widget.rightOffset.r,
        top: widget.topOffset.r,
        bottom: widget.bottomOffset.r,
        child: Container(
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surface,
            borderRadius: radii.radiusExternal,
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.25),
                blurRadius: 2.r,
                offset: Offset(2.0.r, 2.0.r),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: Center(
            child: SingleChildScrollView(
              padding: EdgeInsets.all(10.r),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Symbols.videogame_asset_off_rounded,
                    size: 40.r,
                    color: Theme.of(context).colorScheme.onSurface,
                  ),
                  SizedBox(height: 10.r),
                  Text(
                    AppLocale.noAchievementsFound.getString(context),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurface,
                      fontSize: 13.r,
                    ),
                  ),
                  if (widget.identity != null)
                    RetroAchievementsIdentityNote(
                      identity: widget.identity!,
                      apiKey: widget.apiKey,
                      onPickManualMatch: widget.onPickManualMatch,
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    // Scenario 3: Achievements resolved successfully.
    final allAchievements = _getSortedAchievements();
    final total = allAchievements.length;
    final unlocked = allAchievements
        .where((a) => a.dateEarned != null && a.dateEarned!.isNotEmpty)
        .length;
    final locked = total - unlocked;
    final percentage = total > 0
        ? (unlocked / total * 100).toStringAsFixed(0)
        : '0';
    final achievements = _getFilteredAchievements();
    final filterLabel = switch (_filter) {
      _AchievementFilter.all =>
        RaRecognitionLocale.text(context, RaRecognitionLocale.filterAll),
      _AchievementFilter.locked =>
        '${RaRecognitionLocale.text(context, RaRecognitionLocale.filterLocked)} ($locked)',
      _AchievementFilter.unlocked =>
        '${RaRecognitionLocale.text(context, RaRecognitionLocale.filterUnlocked)} ($unlocked)',
    };

    return Positioned(
      left: widget.leftOffset.r,
      right: widget.rightOffset.r,
      top: widget.topOffset.r,
      bottom: widget.bottomOffset.r,
      child: Container(
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface.withValues(alpha: 0.9),
          borderRadius: radii.radiusExternal,
          boxShadow: [
            BoxShadow(
              color: Theme.of(
                context,
              ).colorScheme.shadow.withValues(alpha: 0.25),
              blurRadius: 2.r,
              offset: Offset(2.0.r, 2.0.r),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header: Contains progress stats and the manual refresh action.
            Padding(
              padding: EdgeInsets.fromLTRB(8.r, 8.r, 8.r, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Symbols.emoji_events_rounded,
                        color: Colors.orange,
                        size: 13.r,
                      ),
                      SizedBox(width: 4.r),
                      Expanded(
                        child: Text(
                          AppLocale.achievements.getString(context),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.onSurface,
                            fontSize: 11.r,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      SizedBox(width: 4.r),
                      Flexible(
                        flex: 0,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                padding: EdgeInsets.symmetric(
                                  horizontal: 5.r,
                                  vertical: 2.r,
                                ),
                                decoration: BoxDecoration(
                                  color: Theme.of(context).colorScheme.onSurface,
                                  borderRadius: radii.radiusInternal,
                                ),
                                child: Text(
                                  '$unlocked/$total ($percentage%)',
                                  style: TextStyle(
                                    color: Theme.of(context).colorScheme.surface,
                                    fontSize: 8.5.r,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              SizedBox(width: 4.r),
                              HeaderActionButton(
                                key: const ValueKey('ra-achievements-filter'),
                                icon: Icon(
                                  _filter == _AchievementFilter.locked
                                      ? Symbols.lock_rounded
                                      : (_filter == _AchievementFilter.unlocked
                                            ? Symbols.check_circle_rounded
                                            : Symbols.filter_list_rounded),
                                  size: 10.r,
                                  color: Theme.of(context).colorScheme.onSecondaryContainer,
                                ),
                                label: filterLabel,
                                onTap: () {
                                  SfxService().playNavSound();
                                  cycleFilter();
                                },
                                backgroundColor: Theme.of(context)
                                    .colorScheme
                                    .secondaryContainer,
                                foregroundColor: Theme.of(context)
                                    .colorScheme
                                    .onSecondaryContainer,
                              ),
                              SizedBox(width: 4.r),
                              HeaderActionButton(
                                icon: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Image.asset(
                                      'assets/images/gamepad/Xbox_View_button.png',
                                      width: 11.r,
                                      height: 11.r,
                                    ),
                                    SizedBox(width: 2.r),
                                    Image.asset(
                                      'assets/images/gamepad/Xbox_X_button.png',
                                      width: 11.r,
                                      height: 11.r,
                                    ),
                                  ],
                                ),
                                label: AppLocale.refresh
                                    .getString(context)
                                    .toUpperCase(),
                                onTap: widget.onRefresh,
                                backgroundColor: Theme.of(
                                  context,
                                ).colorScheme.primary,
                                foregroundColor: Theme.of(
                                  context,
                                ).colorScheme.onPrimary,
                              ),
                              if (widget.onExpand != null) ...[
                                SizedBox(width: 4.r),
                                Tooltip(
                                  message: RaRecognitionLocale.text(
                                    context,
                                    RaRecognitionLocale.expandView,
                                  ),
                                  child: Material(
                                    key: const ValueKey('ra-achievements-expand'),
                                    color: Theme.of(context)
                                        .colorScheme
                                        .surfaceContainerHighest,
                                    borderRadius: radii.radiusInternal,
                                    child: InkWell(
                                      onTap: () {
                                        SfxService().playNavSound();
                                        widget.onExpand!();
                                      },
                                      borderRadius: radii.radiusInternal,
                                      child: Padding(
                                        padding: EdgeInsets.all(3.r),
                                        child: Icon(
                                          Symbols.open_in_full_rounded,
                                          size: 11.r,
                                          color: Theme.of(context)
                                              .colorScheme
                                              .onSurfaceVariant,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                              if (widget.headerAction != null) ...[
                                SizedBox(width: 4.r),
                                widget.headerAction!,
                              ],
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  // Found from the title only: this file may not track in game.
                  if (RetroAchievementsIdentityNote.hasContent(widget.identity))
                    RetroAchievementsIdentityNote(
                      identity: widget.identity!,
                      compact: true,
                      apiKey: widget.apiKey,
                      onPickManualMatch: widget.onPickManualMatch,
                    ),
                  Divider(
                    color: Theme.of(
                      context,
                    ).colorScheme.onSurface.withValues(alpha: 0.1),
                    height: 10.r,
                  ),
                ],
              ),
            ),

            // Content: Dual-pane layout (Metadata on left, Grid on right).
            Expanded(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 8.r),
                child: achievements.isEmpty
                    ? Center(
                        child: Text(
                          RaRecognitionLocale.text(
                            context,
                            _filter == _AchievementFilter.locked
                                ? RaRecognitionLocale.noLockedAchievements
                                : RaRecognitionLocale.noUnlockedAchievements,
                          ),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.onSurface,
                            fontSize: 10.r,
                          ),
                        ),
                      )
                    : Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            flex: 4,
                            child: _SelectedAchievementInfo(
                              achievements: achievements,
                              selectedIndex: _selectedAchievementIndex,
                            ),
                          ),
                          SizedBox(width: 12.r),
                          Expanded(
                            flex: 6,
                            child: _AchievementsGrid(
                              achievements: achievements,
                              selectedIndex: _selectedAchievementIndex,
                              scrollController: _scrollController,
                              getKey: _getAchievementKey,
                              onSelect: (index) {
                                SfxService().playNavSound();
                                setState(() {
                                  _selectedAchievementIndex = index;
                                });
                              },
                            ),
                          ),
                        ],
                      ),
              ),
            ),
            SizedBox(height: 8.r),
          ],
        ),
      ),
    );
  }
}

/// A compact button styled for the achievement header.
class HeaderActionButton extends StatelessWidget {
  final Widget icon;
  final String label;
  final VoidCallback onTap;
  final Color backgroundColor;
  final Color foregroundColor;

  const HeaderActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    required this.backgroundColor,
    required this.foregroundColor,
  });

  @override
  Widget build(BuildContext context) {
    final radii = Theme.of(context).extension<CornerRadii>() ?? CornerRadii.m();
    return Material(
      color: backgroundColor,
      borderRadius: radii.radiusInternal,
      child: InkWell(
        onTap: onTap,
        borderRadius: radii.radiusInternal,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 6.r, vertical: 3.r),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              icon,
              SizedBox(width: 4.r),
              Text(
                label,
                style: TextStyle(
                  color: foregroundColor,
                  fontSize: 8.r,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Pane that displays the title, description, and point value of the focused achievement.
class _SelectedAchievementInfo extends StatelessWidget {
  final List<Achievement> achievements;
  final int selectedIndex;

  const _SelectedAchievementInfo({
    required this.achievements,
    required this.selectedIndex,
  });

  @override
  Widget build(BuildContext context) {
    final radii = Theme.of(context).extension<CornerRadii>() ?? CornerRadii.m();
    if (achievements.isEmpty) return const SizedBox.shrink();
    final safeIndex = selectedIndex.clamp(0, achievements.length - 1);
    final achievement = achievements[safeIndex];
    final isUnlocked =
        achievement.dateEarned != null && achievement.dateEarned!.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Center(
          child: TranslatedAchievementText(
 id: achievement.id, title: achievement.title, description: achievement.description,
            style: TextStyle(
              color: isUnlocked
                  ? Colors.orange
                  : Theme.of(context).colorScheme.onSurface,
              fontSize: 10.r,
              fontWeight: FontWeight.bold,
            ),
            textAlign: TextAlign.center,
          ),
        ),
        SizedBox(height: 4.r),
        Expanded(
          child: SingleChildScrollView(
            child: TranslatedAchievementText(
 id: achievement.id, title: achievement.title, description: achievement.description, showDescription: true,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurface,
                fontSize: 9.r,
                height: 1.4,
              ),
              textAlign: TextAlign.center,
            ),
          ),
        ),
        SizedBox(height: 4.r),
        Center(
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 6.r, vertical: 2.r),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.secondary,
              borderRadius: radii.radiusInternal,
            ),
            child: Text(
              '${achievement.points} ${AppLocale.points.getString(context)}',
              style: TextStyle(color: Colors.white, fontSize: 9.r),
            ),
          ),
        ),
        SizedBox(height: 4.r),
        Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isUnlocked ? Symbols.check_circle_rounded : Symbols.lock_rounded,
                size: 10.r,
                color: isUnlocked ? Colors.greenAccent : Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              SizedBox(width: 3.r),
              Text(
                isUnlocked
                    ? AppLocale.unlocked.getString(context)
                    : RaRecognitionLocale.text(
                        context,
                        RaRecognitionLocale.filterLocked,
                      ),
                style: TextStyle(
                  color: isUnlocked
                      ? Colors.greenAccent
                      : Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 9.r,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Navigable grid of trophy badges loaded dynamically from RetroAchievements infrastructure.
class _AchievementsGrid extends StatelessWidget {
  final List<Achievement> achievements;
  final int selectedIndex;
  final ScrollController scrollController;
  final GlobalKey Function(int) getKey;
  final ValueChanged<int> onSelect;

  const _AchievementsGrid({
    required this.achievements,
    required this.selectedIndex,
    required this.scrollController,
    required this.getKey,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    final radii = Theme.of(context).extension<CornerRadii>() ?? CornerRadii.m();
    return GridView.builder(
      controller: scrollController,
      padding: EdgeInsets.zero,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 6,
        crossAxisSpacing: 4.r,
        mainAxisSpacing: 4.r,
        childAspectRatio: 1.0,
      ),
      itemCount: achievements.length,
      itemBuilder: (context, index) {
        final achievement = achievements[index];
        final isUnlocked =
            achievement.dateEarned != null &&
            achievement.dateEarned!.isNotEmpty;
        final isSelected = index == selectedIndex;

        return GestureDetector(
          key: getKey(index),
          onTap: () => onSelect(index),
          child: Container(
            decoration: BoxDecoration(
              border: Border.all(
                color: isSelected
                    ? Theme.of(context).colorScheme.secondary
                    : (isUnlocked
                          ? Colors.orange.withValues(alpha: 0.5)
                          : Colors.transparent),
                width: isSelected ? 2.r : 1.r,
              ),
              borderRadius: radii.radiusInternal,
            ),
            child: ClipRRect(
              borderRadius: radii.radiusInternal,
              child: Image.network(
                // Use the standard RA Badge CDN protocol for locked vs unlocked icons.
                isUnlocked
                    ? 'https://media.retroachievements.org/Badge/${achievement.badgeName}.png'
                    : 'https://media.retroachievements.org/Badge/${achievement.badgeName}_lock.png',
                cacheWidth: 64,
                fit: BoxFit.cover,
                errorBuilder: (context, error, stackTrace) => ColoredBox(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  child: Icon(
                    Symbols.emoji_events_rounded,
                    size: 18.r,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
