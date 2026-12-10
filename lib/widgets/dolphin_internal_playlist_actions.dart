import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/console_manager_locale.dart';
import '../l10n/dolphin_import_locale.dart';
import '../l10n/dolphin_netplay_locale.dart';
import '../l10n/libretro_locale.dart';
import '../l10n/texture_catalog_locale.dart';
import '../providers/sqlite_config_provider.dart';
import '../screens/libretro/libretro_skin_manager_screen.dart';
import '../services/dolphin_internal_v2_service.dart';
import '../services/dolphin_smart_import_service.dart';
import '../services/dolphin_system_files.dart';
import '../services/embedded_engine_policy.dart';
import '../services/home_music_service.dart';
import '../services/texture_catalog_service.dart';
import '../services/logger_service.dart';
import 'dolphin_netplay_icon.dart';
import 'dolphin_netplay_sheet.dart';
import 'playlist_import_button.dart';

/// An action inside the existing media tab pill, never a positioned overlay.
class DolphinInternalPlaylistActions extends StatefulWidget {
  final String systemFolder;
  final Future<void> Function() onLibraryChanged;
  final ValueChanged<bool>? onInteractionChanged;
  final bool embedded;

  const DolphinInternalPlaylistActions({
    super.key,
    required this.systemFolder,
    required this.onLibraryChanged,
    this.onInteractionChanged,
    this.embedded = false,
  });

  @override
  State<DolphinInternalPlaylistActions> createState() =>
      _DolphinInternalPlaylistActionsState();
}

class _DolphinInternalPlaylistActionsState
    extends State<DolphinInternalPlaylistActions> {
  bool _busy = false;
  bool _interacting = false;
  Set<DolphinIplRegion> _regions = const {};

  bool get _isGameCube => widget.systemFolder.toLowerCase() == 'gc';
  String _text(String key) => DolphinImportLocale.text(context, key);

  @override
  void initState() {
    super.initState();
    // Older builds could copy a valid GameCube image into Wii (or the reverse).
    // Repair those private-library placements silently as soon as either
    // Dolphin playlist is opened, before the user can launch the wrong entry.
    WidgetsBinding.instance.addPostFrameCallback((_) => _repairPlacement());
  }

  void _interaction(bool active) {
    _interacting = active;
    widget.onInteractionChanged?.call(active);
  }

  @override
  void dispose() {
    if (_interacting) widget.onInteractionChanged?.call(false);
    super.dispose();
  }

  Future<void> _refreshChangedSystems(Set<String> systems) async {
    if (!mounted || systems.isEmpty) return;
    final current = widget.systemFolder.toLowerCase();
    final provider = context.read<SqliteConfigProvider>();

    // Refresh the opposite playlist explicitly. The callback refreshes the
    // currently visible playlist and reloads its local game list.
    for (final system in systems) {
      if (system == current) continue;
      await provider.refreshDolphinInternalLibrary(system);
    }
    if (!mounted) return;
    await widget.onLibraryChanged();
  }

  Future<void> _repairPlacement() async {
    try {
      final changed = await DolphinSmartImportService.repairLibraryPlacement();
      if (changed.isNotEmpty && mounted) {
        await _refreshChangedSystems(changed);
      }
    } catch (error) {
      // Placement repair is deliberately silent. A damaged/unknown image is
      // left untouched rather than interrupting library navigation.
      LoggerService.instance.w('Dolphin placement repair skipped: $error');
    }
  }

  Future<void> _opened() async {
    _interaction(true);
    if (!_isGameCube) return;
    try {
      final regions = await DolphinInternalV2Service.installedIplRegions();
      if (mounted) setState(() => _regions = regions);
    } catch (_) {
      // Import remains available if the first inspection cannot read a slot.
    }
  }

  Future<bool> _confirm(String message, {String? title}) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title ?? _text('replaceTitle')),
          content: SingleChildScrollView(child: Text(message)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(_text('cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(_text('continue')),
            ),
          ],
        ),
      ) ??
      false;

  void _notice(String message, {bool long = false}) {
    if (!mounted || message.isEmpty) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        duration: Duration(seconds: long ? 10 : 4),
      ),
    );
  }

  // Build 486: the console's HD textures page (GameCube, Wii).
  Future<void> _openTextures() async {
    _interaction(true);
    try {
      final opened = await TextureCatalogService.openConsole(widget.systemFolder);
      if (!opened && mounted) _notice(TextureCatalogLocale.text(Localizations.localeOf(context), 'openFailed'));
    } finally {
      if (mounted) _interaction(false);
    }
  }

  /// GameCube or Wii skins (docs/dolphin-skins.md): the same manager as the
  /// embedded libretro consoles.
  Future<void> _openSkins() async {
    _interaction(true);
    try {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => LibretroSkinManagerScreen(console: _isGameCube ? 'gc' : 'wii'),
        ),
      );
    } finally {
      if (mounted) _interaction(false);
    }
  }

  Future<void> _openNetPlay() async {
    _interaction(true);
    try {
      await DolphinNetPlaySheet.open(
        context,
        systemFolder: widget.systemFolder,
      );
    } finally {
      if (mounted) _interaction(false);
    }
  }

  Future<void> _selected(String action) async {
    if (_busy) return;
    if (action == 'netplay') {
      await _openNetPlay();
      return;
    }
    if (action == 'textures') {
      await _openTextures();
      return;
    }
    if (action == 'skins') {
      await _openSkins();
      return;
    }
    setState(() => _busy = true);
    try {
      int? count;
      if (action == 'wiiMenu' && !_isGameCube) {
        // Build 448: Dolphin switched off for the Wii (Consoles tab or
        // Settings › General) launches nothing, the Wii Menu included.
        final policy = EmbeddedEnginePolicy.instance;
        await policy.load();
        if (!mounted) return;
        if (!policy.allows('wii')) {
          _notice(
            ConsoleManagerLocale.format(
              Localizations.localeOf(context),
              ConsoleManagerLocale.launchEngineOff,
              <String, Object?>{'console': 'Nintendo Wii'},
            ),
          );
          return;
        }
        // Outside the game launch dialog: the ambient music fades out before
        // Dolphin starts and comes back when its session ends (Build 448).
        final report = await HomeMusicService().holdForSideSession(
          launch: DolphinInternalV2Service.launchWiiMenu,
          started: (report) => report.ready,
          ended: () =>
              HomeMusicService.embeddedSessionEnded('ios_dolphin_internal'),
        );
        if (!report.ready) {
          _notice(
            report.failedStage == 'wii.menu_missing'
                ? _text('wiiMenuMissing')
                : report.message.isNotEmpty
                ? report.message
                : _text('wiiMenuFailed'),
          );
        }
      } else if (action == 'games') {
        final result = await DolphinSmartImportService.importGames(
          requestedSystem: widget.systemFolder,
        );
        // A file already on disk but missing from the list is shown too.
        if (result.imported > 0 || result.alreadyPresent > 0) {
          await _refreshChangedSystems(
            result.changedSystems.isEmpty
                ? <String>{widget.systemFolder.toLowerCase()}
                : result.changedSystems,
          );
        }
        if (!mounted) return;
        _notice(result.summary(_text), long: true);
      } else if (action.startsWith('ipl:')) {
        final region = DolphinIplRegion.values.byName(action.substring(4));
        if (await DolphinInternalV2Service.importIpl(region)) count = 1;
      } else if (action == 'wiiFiles') {
        if (!await _confirm(_text('filesHelp')) || !mounted) return;
        count = await DolphinInternalV2Service.importWiiSystemFiles();
      } else {
        final fromShared = action == 'shared';
        if (fromShared) {
          await DolphinInternalV2Service.sharedSystemDirectory(
            widget.systemFolder,
          );
          if (!mounted) return;
          if (!await _confirm(
                _text('sharedHelp')
                    .replaceAll('{system}', _isGameCube ? 'GameCube' : 'Wii'),
                title: _text('shared'),
              ) ||
              !mounted) {
            return;
          }
        }
        if (!_isGameCube &&
            (!await _confirm(_text('replaceWii')) || !mounted)) {
          return;
        }
        count = await DolphinInternalV2Service.importSystemFolder(
          widget.systemFolder,
          fromShared: fromShared,
        );
      }
      if (!mounted) return;
      if (count != null) {
        _notice(_text('imported').replaceAll('{count}', '$count'));
      }
    } catch (error) {
      LoggerService.instance.w('Dolphin playlist action failed: $error');
      if (!mounted) return;
      final code = error is DolphinSystemFilesException ? error.code : '';
      final entry =
          error is DolphinSystemFilesException ? error.detail : null;
      final key = switch (code) {
        'invalidWii' => entry == null ? 'invalidWii' : 'invalidWiiEntry',
        'copyFailed' => 'copyFailedSystem',
        'unsafePath' => 'unsafePathSystem',
        'invalidWiiFile' => 'filesHelp',
        'invalidIpl' || 'invalidGameCube' => 'invalidIpl',
        'busy' => 'busy',
        'wiiMenuMissing' => 'wiiMenuMissing',
        _ => error is FormatException ? 'invalidIpl' : 'failed',
      };
      _notice(_text(key).replaceAll('{entry}', entry ?? ''), long: true);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _interaction(false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isIOS ||
        !DolphinInternalV2Service.isDolphinSystem(widget.systemFolder)) {
      return const SizedBox.shrink();
    }
    return PlaylistImportButton(
      menuKey: const ValueKey('dolphin-import-menu'),
      tooltip: _text('import'),
      busy: _busy,
      embedded: widget.embedded,
      onOpened: _opened,
      onCanceled: () => _interaction(false),
      onSelected: _selected,
      items: (context) => [
        PopupMenuItem(value: 'games', child: Text(_text('games'))),
        PopupMenuItem(
          key: const ValueKey('dolphin-netplay'),
          value: 'netplay',
          child: Row(
            children: [
              DolphinNetPlayIcon(
                size: 20,
                color: Theme.of(context).colorScheme.onSurface,
              ),
              const SizedBox(width: 10),
              Text(DolphinNetPlayLocale.text(context, 'title')),
            ],
          ),
        ),
        const PopupMenuDivider(),
        if (!_isGameCube) ...[
          PopupMenuItem(
            value: 'wiiMenu',
            child: Text(_text('launchWiiMenu')),
          ),
          const PopupMenuDivider(),
          PopupMenuItem(value: 'folder', child: Text(_text('wiiFolder'))),
          PopupMenuItem(value: 'wiiFiles', child: Text(_text('wiiFiles'))),
        ] else ...[
          PopupMenuItem(value: 'folder', child: Text(_text('gcFolder'))),
          for (final region in DolphinIplRegion.values)
            PopupMenuItem(
              value: 'ipl:${region.name}',
              child: Text(
                '${_regions.contains(region) ? '✓ ' : ''}${_text('ipl').replaceAll('{region}', region.name.toUpperCase())}',
              ),
            ),
        ],
        const PopupMenuDivider(),
        PopupMenuItem(value: 'shared', child: Text(_text('shared'))),
        PopupMenuItem(
          key: const ValueKey('dolphin-skins'),
          value: 'skins',
          child: Text(LibretroLocale.text(context, 'skins')),
        ),
        if (TextureCatalogService.supports(widget.systemFolder))
          PopupMenuItem(
            value: 'textures',
            child: Text(TextureCatalogLocale.text(Localizations.localeOf(context), 'menuTitle')),
          ),
      ],
    );
  }
}
