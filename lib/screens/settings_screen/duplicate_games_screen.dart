import 'dart:async';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../l10n/duplicate_games_locale.dart';
import '../../providers/file_provider.dart';
import '../../providers/sqlite_config_provider.dart';
import '../../providers/sqlite_database_provider.dart';
import '../../services/duplicate_game_cleaner.dart';
import '../../widgets/confirm_action_dialog.dart';
import '../libretro/libretro_skin_manager_screen.dart';

/// Settings › Tools › "Remove Duplicate Games".
///
/// Scans the user's SQLite game library for duplicate ROMs within each system,
/// marks the best copy per game as kept, pre-selects redundant copies so the
/// user can remove all duplicates in one action, and allows overriding which
/// copy is kept before confirming deletion.
class DuplicateGamesScreen extends StatefulWidget {
  const DuplicateGamesScreen({super.key});

  @override
  State<DuplicateGamesScreen> createState() => _DuplicateGamesScreenState();
}

class _DuplicateGamesScreenState extends State<DuplicateGamesScreen>
    with LibretroPageNavigation<DuplicateGamesScreen> {
  List<DuplicateGameGroup> _groups = const [];
  final Map<String, String> _keptByGroup = <String, String>{};
  final Set<String> _selectedForDeletion = <String>{};

  String? _systemFilter;
  bool _scanning = true;
  bool _deleting = false;
  int _deletedDone = 0;
  int _deletedTotal = 0;
  String? _statusMessage;
  bool _statusIsError = false;

  String _t(String key) => DuplicateGamesLocale.text(context, key);
  String _tf(String key, Map<String, Object?> params) =>
      DuplicateGamesLocale.format(context, key, params);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_scan());
    });
  }

  Future<void> _scan({String? keepStatusMessage, bool keepStatusIsError = false}) async {
    if (_deleting) return;
    setState(() {
      _scanning = true;
      _statusMessage = keepStatusMessage;
      _statusIsError = keepStatusIsError;
    });

    try {
      final lang =
          Localizations.maybeLocaleOf(context)?.languageCode ??
          context.read<SqliteConfigProvider>().config.appLanguage;
      final groups = await DuplicateGameCleaner.scanLibrary(
        preferredLanguageCode: lang,
      );
      if (!mounted) return;

      final kept = <String, String>{};
      final selected = <String>{};
      for (final group in groups) {
        kept[group.id] = group.recommendedKeepId;
        for (final c in group.candidates) {
          if (c.id != group.recommendedKeepId) {
            selected.add(c.id);
          }
        }
      }

      final availableSystems = groups
          .map((g) => g.systemFolderName)
          .toSet();
      final nextFilter =
          (_systemFilter != null && availableSystems.contains(_systemFilter))
              ? _systemFilter
              : null;

      setState(() {
        _groups = groups;
        _keptByGroup
          ..clear()
          ..addAll(kept);
        _selectedForDeletion
          ..clear()
          ..addAll(selected);
        _systemFilter = nextFilter;
        _scanning = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _scanning = false;
        _statusMessage = _tf(DuplicateGamesLocale.scanFailed, {'error': error});
        _statusIsError = true;
      });
    }
  }

  List<DuplicateGameGroup> get _visibleGroups {
    if (_systemFilter == null) return _groups;
    return _groups
        .where((g) => g.systemFolderName == _systemFilter)
        .toList(growable: false);
  }

  List<DuplicateGameCandidate> _visibleDeletableCandidates() {
    final out = <DuplicateGameCandidate>[];
    for (final group in _visibleGroups) {
      final keptId = _keptByGroup[group.id] ?? group.recommendedKeepId;
      for (final c in group.candidates) {
        if (c.id != keptId) out.add(c);
      }
    }
    return out;
  }

  int get _selectedCount => _selectedForDeletion.length;

  int get _selectedBytes {
    var total = 0;
    for (final group in _groups) {
      for (final c in group.candidates) {
        if (_selectedForDeletion.contains(c.id)) {
          total += c.sizeBytes;
        }
      }
    }
    return total;
  }

  void _toggleCandidate(DuplicateGameGroup group, DuplicateGameCandidate c) {
    if (_deleting) return;
    final keptId = _keptByGroup[group.id] ?? group.recommendedKeepId;
    if (c.id == keptId) return;
    setState(() {
      if (!_selectedForDeletion.add(c.id)) {
        _selectedForDeletion.remove(c.id);
      }
    });
  }

  void _setKeptCandidate(DuplicateGameGroup group, DuplicateGameCandidate next) {
    if (_deleting) return;
    final previousKeptId = _keptByGroup[group.id] ?? group.recommendedKeepId;
    if (previousKeptId == next.id) return;
    setState(() {
      _keptByGroup[group.id] = next.id;
      _selectedForDeletion.remove(next.id);
      _selectedForDeletion.add(previousKeptId);
    });
  }

  void _toggleSelectAllVisible() {
    if (_deleting) return;
    final deletable = _visibleDeletableCandidates();
    if (deletable.isEmpty) return;
    final allSelected = deletable.every(
      (c) => _selectedForDeletion.contains(c.id),
    );
    setState(() {
      if (allSelected) {
        for (final c in deletable) {
          _selectedForDeletion.remove(c.id);
        }
      } else {
        for (final c in deletable) {
          _selectedForDeletion.add(c.id);
        }
      }
    });
  }

  Future<void> _confirmAndDelete() async {
    if (_deleting || _selectedForDeletion.isEmpty) return;
    final count = _selectedCount;
    final bytes = _selectedBytes;
    final body = bytes > 0
        ? _tf(DuplicateGamesLocale.confirmBodyWithSize, {
            'count': count,
            'size': DuplicateGameCleaner.formatBytes(bytes),
          })
        : _tf(DuplicateGamesLocale.confirmBody, {'count': count});

    final confirmed = await ConfirmActionDialog.show(
      context,
      title: _t(DuplicateGamesLocale.confirmTitle),
      body: body,
      confirmLabel: _t(DuplicateGamesLocale.confirmButton),
      icon: Symbols.delete_rounded,
    );
    if (!confirmed || !mounted) return;

    setState(() {
      _deleting = true;
      _deletedDone = 0;
      _deletedTotal = count;
      _statusMessage = null;
      _statusIsError = false;
    });

    final fileProvider = context.read<FileProvider>();
    final configProvider = context.read<SqliteConfigProvider>();
    final dbProvider = context.read<SqliteDatabaseProvider>();

    final result = await DuplicateGameCleaner.deleteSelected(
      groups: _groups,
      selectedIds: Set<String>.from(_selectedForDeletion),
      fileProvider: fileProvider,
      onProgress: (done, total) {
        if (!mounted) return;
        setState(() {
          _deletedDone = done;
          _deletedTotal = total;
        });
      },
    );

    // Refresh any affected embedded libraries and reload the SQLite database so
    // the rest of RewindBox immediately reflects the cleaned library.
    for (final sys in result.affectedSystems) {
      try {
        if (sys == 'ps2') {
          await configProvider.refreshArmsx2InternalLibrary();
        } else if (sys == 'gc' || sys == 'wii') {
          await configProvider.refreshDolphinInternalLibrary(sys);
        } else if (sys == 'xbox360') {
          await configProvider.refreshXeniaInternalLibrary();
        } else if (sys == 'switch2') {
          await configProvider.refreshS2ArmInternalLibrary();
        } else if (sys == 'vita') {
          await configProvider.refreshHinokiInternalLibrary();
        }
      } catch (_) {
        // Best-effort refresh; loadDatabase() still synchronizes SQLite state.
      }
    }
    await configProvider.refreshDetectedSystems();
    await dbProvider.loadDatabase();

    if (!mounted) return;
    final String summary;
    final bool hasErrors = result.failures.isNotEmpty;
    if (hasErrors) {
      summary = _tf(DuplicateGamesLocale.doneWithErrors, {
        'deleted': result.deletedCount,
        'failed': result.failures.length,
      });
    } else if (result.freedBytes > 0) {
      summary = _tf(DuplicateGamesLocale.doneSummaryWithSize, {
        'count': result.deletedCount,
        'size': DuplicateGameCleaner.formatBytes(result.freedBytes),
      });
    } else {
      summary = _tf(DuplicateGamesLocale.doneSummary, {
        'count': result.deletedCount,
      });
    }

    setState(() {
      _deleting = false;
    });
    await _scan(keepStatusMessage: summary, keepStatusIsError: hasErrors);
  }

  String _reasonLabel(DuplicateMatchReason reason) {
    return switch (reason) {
      DuplicateMatchReason.sameHash => _t(DuplicateGamesLocale.reasonSameHash),
      DuplicateMatchReason.sameTitleId => _t(
        DuplicateGamesLocale.reasonSameTitleId,
      ),
      DuplicateMatchReason.sameFile => _t(DuplicateGamesLocale.reasonSameFile),
      DuplicateMatchReason.sameTitle => _t(
        DuplicateGamesLocale.reasonSameTitle,
      ),
    };
  }

  String _shortParent(String romPath) {
    final uri = Uri.tryParse(romPath);
    if (uri != null && uri.hasScheme && uri.scheme != 'file') {
      return romPath;
    }
    final dir = p.dirname(romPath);
    final parentName = p.basename(dir);
    final grandParent = p.basename(p.dirname(dir));
    if (parentName.isEmpty || parentName == '.') return romPath;
    if (grandParent.isNotEmpty && grandParent != '.' && grandParent != '/') {
      return '$grandParent/$parentName';
    }
    return parentName;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final visible = _visibleGroups;
    final visibleDeletable = _visibleDeletableCandidates();
    final allVisibleSelected =
        visibleDeletable.isNotEmpty &&
        visibleDeletable.every((c) => _selectedForDeletion.contains(c.id));

    // Unique systems that currently have duplicates, in display order.
    final systemsWithDupes = <String, String>{};
    for (final group in _groups) {
      systemsWithDupes.putIfAbsent(
        group.systemFolderName,
        () => group.systemLabel,
      );
    }

    return PopScope(
      canPop: !_deleting,
      child: Scaffold(
        appBar: AppBar(
          title: Text(_t(DuplicateGamesLocale.screenTitle)),
          actions: [
            IconButton(
              tooltip: _t(DuplicateGamesLocale.rescan),
              onPressed: (_scanning || _deleting) ? null : () => _scan(),
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              if (_statusMessage != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: (_statusIsError ? scheme.error : scheme.primary)
                          .withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: (_statusIsError ? scheme.error : scheme.primary)
                            .withValues(alpha: 0.35),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          _statusIsError
                              ? Symbols.warning_rounded
                              : Symbols.check_circle_rounded,
                          size: 20,
                          color:
                              _statusIsError ? scheme.error : scheme.primary,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            _statusMessage!,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: scheme.onSurface,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

              if (_scanning)
                Expanded(
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(),
                        const SizedBox(height: 16),
                        Text(
                          _t(DuplicateGamesLocale.scanning),
                          style: theme.textTheme.bodyMedium,
                        ),
                      ],
                    ),
                  ),
                )
              else if (_groups.isEmpty)
                Expanded(
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.verified_outlined,
                            size: 52,
                            color: scheme.primary,
                          ),
                          const SizedBox(height: 14),
                          Text(
                            _t(DuplicateGamesLocale.noDuplicatesTitle),
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            _t(DuplicateGamesLocale.noDuplicatesBody),
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: scheme.onSurface.withValues(alpha: 0.7),
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              else ...[
                // Summary & select-all bar.
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _selectedBytes > 0
                              ? _tf(DuplicateGamesLocale.summaryWithSize, {
                                  'groups': visible.length,
                                  'selected': _selectedCount,
                                  'size': DuplicateGameCleaner.formatBytes(
                                    _selectedBytes,
                                  ),
                                })
                              : _tf(DuplicateGamesLocale.summary, {
                                  'groups': visible.length,
                                  'selected': _selectedCount,
                                }),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: _deleting ? null : _toggleSelectAllVisible,
                        icon: Icon(
                          allVisibleSelected
                              ? Icons.deselect_rounded
                              : Icons.select_all_rounded,
                          size: 18,
                        ),
                        label: Text(
                          allVisibleSelected
                              ? _t(DuplicateGamesLocale.deselectAll)
                              : _t(DuplicateGamesLocale.selectAll),
                        ),
                      ),
                    ],
                  ),
                ),

                // Optional per-system filter chips when >= 2 systems have duplicates.
                if (systemsWithDupes.length > 1)
                  SizedBox(
                    height: 40,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            label: Text(_t(DuplicateGamesLocale.allSystems)),
                            selected: _systemFilter == null,
                            onSelected: _deleting
                                ? null
                                : (_) => setState(() => _systemFilter = null),
                          ),
                        ),
                        for (final entry in systemsWithDupes.entries)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ChoiceChip(
                              label: Text(entry.value),
                              selected: _systemFilter == entry.key,
                              onSelected: _deleting
                                  ? null
                                  : (_) => setState(
                                      () => _systemFilter = entry.key,
                                    ),
                            ),
                          ),
                      ],
                    ),
                  ),

                const SizedBox(height: 6),

                // Duplicate groups list.
                Expanded(
                  child: ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                    itemCount: visible.length,
                    itemBuilder: (context, index) =>
                        _buildGroupCard(context, visible[index]),
                  ),
                ),

                // Bottom action footer.
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLow,
                    border: Border(
                      top: BorderSide(
                        color: scheme.outlineVariant.withValues(alpha: 0.4),
                      ),
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_deleting) ...[
                        LinearProgressIndicator(
                          value: _deletedTotal <= 0
                              ? null
                              : _deletedDone / _deletedTotal,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _tf(DuplicateGamesLocale.deletingProgress, {
                            'done': _deletedDone,
                            'total': _deletedTotal,
                          }),
                          style: theme.textTheme.bodySmall,
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 8),
                      ] else ...[
                        Text(
                          _t(DuplicateGamesLocale.safetyHint),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurface.withValues(alpha: 0.65),
                          ),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 8),
                      ],
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: scheme.error,
                          foregroundColor: scheme.onError,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                        onPressed:
                            (_deleting || _selectedCount == 0)
                                ? null
                                : _confirmAndDelete,
                        icon: const Icon(Symbols.delete_rounded),
                        label: Text(
                          _selectedBytes > 0
                              ? _tf(DuplicateGamesLocale.deleteActionWithSize, {
                                  'count': _selectedCount,
                                  'size': DuplicateGameCleaner.formatBytes(
                                    _selectedBytes,
                                  ),
                                })
                              : _tf(DuplicateGamesLocale.deleteAction, {
                                  'count': _selectedCount,
                                }),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildGroupCard(BuildContext context, DuplicateGameGroup group) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final keptId = _keptByGroup[group.id] ?? group.recommendedKeepId;

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    group.systemLabel,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    group.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  _reasonLabel(group.reason),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurface.withValues(alpha: 0.6),
                  ),
                ),
              ],
            ),
            const Divider(height: 14),
            for (final candidate in group.candidates)
              _buildCandidateRow(
                context,
                group: group,
                candidate: candidate,
                isKept: candidate.id == keptId,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCandidateRow(
    BuildContext context, {
    required DuplicateGameGroup group,
    required DuplicateGameCandidate candidate,
    required bool isKept,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isChecked = !isKept && _selectedForDeletion.contains(candidate.id);
    final metaParts = <String>[
      if (candidate.formatLabel.isNotEmpty) candidate.formatLabel,
      if (candidate.regionLabel.isNotEmpty) candidate.regionLabel,
      if (candidate.sizeBytes > 0)
        DuplicateGameCleaner.formatBytes(candidate.sizeBytes),
      _shortParent(candidate.game.romPath),
    ];

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      decoration: BoxDecoration(
        color: isKept
            ? Colors.green.withValues(alpha: 0.10)
            : (isChecked
                  ? scheme.error.withValues(alpha: 0.08)
                  : Colors.transparent),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isKept
              ? Colors.green.withValues(alpha: 0.35)
              : (isChecked
                    ? scheme.error.withValues(alpha: 0.25)
                    : scheme.outlineVariant.withValues(alpha: 0.25)),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: _deleting || isKept
            ? null
            : () => _toggleCandidate(group, candidate),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              if (isKept)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8),
                  child: Icon(
                    Symbols.check_circle_rounded,
                    color: Colors.green,
                    size: 22,
                  ),
                )
              else
                Checkbox(
                  value: isChecked,
                  onChanged: _deleting
                      ? null
                      : (_) => _toggleCandidate(group, candidate),
                ),
              const SizedBox(width: 4),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      candidate.game.filename,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: isKept ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Wrap(
                      spacing: 6,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          metaParts.join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurface.withValues(alpha: 0.65),
                          ),
                        ),
                        if (candidate.game.isFavorite)
                          _miniTag(
                            context,
                            _t(DuplicateGamesLocale.favoriteBadge),
                            Colors.amber.shade700,
                          ),
                        if ((candidate.game.playTime ?? 0) > 0 ||
                            candidate.game.lastPlayed != null)
                          _miniTag(
                            context,
                            _t(DuplicateGamesLocale.playedBadge),
                            scheme.primary,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (isKept)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.green.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    _t(DuplicateGamesLocale.keptBadge),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: Colors.green.shade400,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                )
              else
                TextButton(
                  onPressed: _deleting
                      ? null
                      : () => _setKeptCandidate(group, candidate),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  child: Text(_t(DuplicateGamesLocale.keepThisCopy)),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _miniTag(BuildContext context, String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: color,
          fontSize: 10,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
