import 'dart:async';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../../../l10n/ra_recognition_locale.dart';
import '../../../../models/game_model.dart';
import '../../../../models/system_model.dart';
import '../../../../repositories/retro_achievements_repository.dart';
import '../../../../services/game_service.dart' show GamepadNavigationManager;
import '../../../../services/logger_service.dart';
import '../../../../services/retroachievements_hash_service.dart';
import '../../../../utils/gamepad_nav.dart';

/// Controller-friendly dialog allowing the player to manually link a library
/// game to a RetroAchievements entry (preview only) or restore automatic
/// hash-based detection.
class RaMatchPickerDialog extends StatefulWidget {
  const RaMatchPickerDialog({
    super.key,
    required this.game,
    required this.system,
    this.currentGameId,
    this.isManualMatch = false,
  });

  final GameModel game;
  final SystemModel system;
  final int? currentGameId;
  final bool isManualMatch;

  static Future<bool> show(
    BuildContext context, {
    required GameModel game,
    required SystemModel system,
    int? currentGameId,
    bool isManualMatch = false,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (_) => RaMatchPickerDialog(
        game: game,
        system: system,
        currentGameId: currentGameId,
        isManualMatch: isManualMatch,
      ),
    );
    return result ?? false;
  }

  @override
  State<RaMatchPickerDialog> createState() => _RaMatchPickerDialogState();
}

class _RaMatchPickerDialogState extends State<RaMatchPickerDialog> {
  static final _log = LoggerService.instance;
  static const _layerId = 'ra_match_picker_dialog';
  static const _debounceDuration = Duration(milliseconds: 280);

  late final GamepadNavigation _gamepadNav;
  late final TextEditingController _queryController;
  final FocusNode _queryFocus = FocusNode();
  final ScrollController _scrollController = ScrollController();

  List<RaGameListEntry> _results = const [];
  bool _searching = false;
  int _selectedIndex = 0;
  Timer? _debounce;

  int? get _resetIndex => widget.isManualMatch ? _results.length : null;
  int get _closeIndex => _results.length + (widget.isManualMatch ? 1 : 0);
  int get _itemCount => _closeIndex + 1;

  @override
  void initState() {
    super.initState();
    _queryController = TextEditingController(text: _initialQuery());
    _gamepadNav = GamepadNavigation(
      onNavigateUp: _moveUp,
      onNavigateDown: _moveDown,
      onSelectItem: _activate,
      onBack: _handleBack,
      isTextFieldFocused: () => _queryFocus.hasFocus,
      allowRepeat: false,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        _layerId,
        onActivate: _gamepadNav.activate,
        onDeactivate: _gamepadNav.deactivate,
      );
    });
    unawaited(_search(_queryController.text));
  }

  @override
  void dispose() {
    _debounce?.cancel();
    GamepadNavigationManager.popLayer(_layerId);
    _gamepadNav.dispose();
    _queryController.dispose();
    _queryFocus.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  String _initialQuery() {
    final raw = widget.game.name.isNotEmpty
        ? widget.game.name
        : widget.game.romname;
    return raw
        .replaceAll(RegExp(r'\.[A-Za-z0-9]{1,5}$'), '')
        .replaceAll(RegExp(r'\s*\([^)]*\)'), '')
        .replaceAll(RegExp(r'\s*\[[^\]]*\]'), '')
        .trim();
  }

  void _onQueryChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(_debounceDuration, () => unawaited(_search(value)));
  }

  Future<void> _search(String query) async {
    final consoleId = widget.system.raId;
    if (consoleId == null || consoleId.isEmpty) {
      if (mounted) setState(() => _results = const []);
      return;
    }
    if (mounted) setState(() => _searching = true);
    try {
      final rows = await RetroAchievementsRepository.searchRaGamesByTitle(
        consoleId,
        query,
      );
      if (!mounted) return;
      setState(() {
        _results = rows;
        _searching = false;
        _selectedIndex = _selectedIndex.clamp(0, _itemCount - 1);
      });
    } catch (e) {
      _log.w('RA manual match search failed: $e');
      if (!mounted) return;
      setState(() {
        _results = const [];
        _searching = false;
      });
    }
  }

  void _moveUp() {
    if (_queryFocus.hasFocus || _selectedIndex <= 0) return;
    setState(() => _selectedIndex--);
  }

  void _moveDown() {
    if (_queryFocus.hasFocus || _selectedIndex >= _itemCount - 1) return;
    setState(() => _selectedIndex++);
  }

  void _handleBack() {
    if (_queryFocus.hasFocus) {
      _queryFocus.unfocus();
      return;
    }
    Navigator.of(context).pop(false);
  }

  void _activate() {
    if (_queryFocus.hasFocus) {
      _queryFocus.unfocus();
      return;
    }
    if (_selectedIndex < _results.length) {
      unawaited(_selectEntry(_results[_selectedIndex]));
    } else if (_resetIndex != null && _selectedIndex == _resetIndex) {
      unawaited(_restoreAutomatic());
    } else {
      Navigator.of(context).pop(false);
    }
  }

  Future<void> _selectEntry(RaGameListEntry entry) async {
    final romPath = widget.game.romPath;
    if (romPath == null || romPath.isEmpty) return;
    await RetroAchievementsHashService.identityStore.saveGameId(
      romPath,
      entry.gameId,
      source: 'manual',
    );
    if (mounted) Navigator.of(context).pop(true);
  }

  Future<void> _restoreAutomatic() async {
    final romPath = widget.game.romPath;
    if (romPath == null || romPath.isEmpty) return;
    await RetroAchievementsHashService.identityStore.clearManualGameId(romPath);
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;
    return AlertDialog(
      title: Text(RaRecognitionLocale.text(context, RaRecognitionLocale.pickerTitle)),
      content: SizedBox(
        width: 520,
        height: 360,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              RaRecognitionLocale.text(
                context,
                RaRecognitionLocale.pickerSubtitle,
              ),
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _queryController,
              focusNode: _queryFocus,
              onChanged: _onQueryChanged,
              decoration: InputDecoration(
                prefixIcon: const Icon(Symbols.search_rounded),
                hintText: RaRecognitionLocale.text(
                  context,
                  RaRecognitionLocale.searchPlaceholder,
                ),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            if (_searching) const LinearProgressIndicator(),
            Expanded(
              child: _results.isEmpty && !_searching
                  ? Center(
                      child: Text(
                        RaRecognitionLocale.text(
                          context,
                          RaRecognitionLocale.noResults,
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scrollController,
                      itemCount: _results.length,
                      itemBuilder: (context, index) {
                        final item = _results[index];
                        final selected = index == _selectedIndex;
                        final current = item.gameId == widget.currentGameId;
                        return ListTile(
                          dense: true,
                          selected: selected,
                          selectedTileColor: primary.withValues(alpha: 0.16),
                          leading: Icon(
                            current
                                ? Symbols.check_circle_rounded
                                : Symbols.trophy_rounded,
                            color: current ? Colors.green : Colors.orange,
                          ),
                          title: Text(
                            item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${item.consoleName} · ${RaRecognitionLocale.format(context, RaRecognitionLocale.achievementsCount, {'count': '${item.numAchievements}'})}',
                          ),
                          onTap: () => unawaited(_selectEntry(item)),
                        );
                      },
                    ),
            ),
            const Divider(height: 8),
            if (widget.isManualMatch)
              TextButton.icon(
                style: TextButton.styleFrom(
                  side: _selectedIndex == _resetIndex
                      ? BorderSide(color: primary)
                      : BorderSide.none,
                ),
                onPressed: () => unawaited(_restoreAutomatic()),
                icon: const Icon(Symbols.restart_alt_rounded),
                label: Text(
                  RaRecognitionLocale.text(
                    context,
                    RaRecognitionLocale.restoreAuto,
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(
            side: _selectedIndex == _closeIndex
                ? BorderSide(color: primary)
                : BorderSide.none,
          ),
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(
            RaRecognitionLocale.text(context, RaRecognitionLocale.close),
          ),
        ),
      ],
    );
  }
}
