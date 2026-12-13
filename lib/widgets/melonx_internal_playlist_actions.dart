import '../l10n/melonx_transfer_locale.dart';
import '../l10n/melonx_unreal_profile_locale.dart';
import 'melonx_transfer_dialog.dart';
import 'playlist_import_button.dart';
import 'melonx_hogwarts_graphics_options.dart';
import 'melonx_unreal_profile_dialog.dart';
import 'melonx_profiles_dialog.dart';
import 'melonx_mods_dialog.dart';

import 'dart:io';
import 'dart:async';

import 'package:external_folder_access/external_folder_access.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:provider/provider.dart';

import '../l10n/library_link_locale.dart';
import '../l10n/libretro_locale.dart';
import '../l10n/melonx_library_locale.dart';
import '../l10n/melonx_mods_locale.dart';
import '../l10n/enhancements_locale.dart';
import '../models/game_model.dart';
import '../models/system_model.dart';
import '../screens/enhancements/enhancements_screen.dart';
import '../l10n/switch_online_locale.dart';
import '../providers/sqlite_config_provider.dart';
import '../screens/libretro/libretro_skin_manager_screen.dart';
import '../services/frontend_media_gate.dart';
import '../services/logger_service.dart';
import '../services/melonx_internal_service.dart';
import '../services/melonx_embedded_library_service.dart';
import '../services/melonx_library_scanner.dart';
import '../services/melonx_file_transaction.dart';
import '../services/melonx_import_progress.dart';
import '../services/storage/storage_import_activity.dart';

/// Localized text for a failed Switch library action.
///
/// A message that is a known key (optionally `key:detail`) is translated,
/// the detail filling `{detail}` or following the sentence. Anything else
/// (a native diagnostic, a system error, an unexpected exception) is shown
/// after the generic sentence, so the cause is never hidden. A folder the
/// system picker could not give (picker already open, access refused or
/// lost) gets [folderFailure]'s sentence, which names that reason.
@visibleForTesting
String melonxFailureMessage(
  Object error,
  String Function(String key) t, {
  String Function(Object error)? folderFailure,
}) {
  if (error is ExternalFolderAccessException) {
    return folderFailure?.call(error) ?? t('folderAccessLost');
  }
  if (error is MelonxTransferCancelled) return t('cancelled');
  if (error.toString().contains('libraryBusy')) return t('libraryBusy');
  final known = MelonxTransferLocale.values['en']!;
  String withDetail(String key, String detail) {
    final text = t(key);
    if (text.contains('{detail}')) return text.replaceAll('{detail}', detail);
    if (detail.isEmpty) return text;
    final shown = detail.length > melonxFailureDetailLimit
        ? '${detail.substring(0, melonxFailureDetailLimit)}…'
        : detail;
    return '$text $shown';
  }

  if (error is MelonxContentException) {
    // A specific native code has its own sentence; the generic one is
    // followed by the native diagnostic.
    return error.code != 'failed' && known.containsKey(error.code)
        ? t(error.code)
        : withDetail('failed', error.message.trim());
  }
  final String raw = switch (error) {
    FormatException() => error.message,
    FileSystemException() => [
      error.message,
      if (error.osError?.message.isNotEmpty == true) error.osError!.message,
    ].join(' '),
    PlatformException() => error.message ?? error.code,
    StateError() => error.message,
    _ => '$error',
  };
  final separator = raw.indexOf(':');
  final key = separator > 0 ? raw.substring(0, separator) : raw;
  if (known.containsKey(key)) {
    return withDetail(
      key,
      separator > 0 ? raw.substring(separator + 1).trim() : '',
    );
  }
  return withDetail('failed', raw.trim());
}

/// Characters of a technical detail shown in a notice; app.log has it all.
const int melonxFailureDetailLimit = 240;

class MelonxInternalPlaylistActions extends StatefulWidget {
  const MelonxInternalPlaylistActions({
    super.key,
    required this.onLibraryChanged,
    this.onInteractionChanged,
    this.embedded = false,
    this.gamePath,
    this.titleId,
    this.onDelete,
    this.game,
    this.system,
  });
  final Future<void> Function() onLibraryChanged;
  final ValueChanged<bool>? onInteractionChanged;
  final bool embedded;
  final String? gamePath;
  final String? titleId;

  /// The selected game and its system: Cheats & Enhancements opens on them.
  final GameModel? game;
  final SystemModel? system;
  final Future<void> Function()? onDelete;
  @override
  State<MelonxInternalPlaylistActions> createState() =>
      _MelonxInternalPlaylistActionsState();
}

class _MelonxInternalPlaylistActionsState
    extends State<MelonxInternalPlaylistActions>
    with WidgetsBindingObserver {
  bool _busy = false;
  bool _interacting = false;
  Future<void>? _recovering;
  Timer? _afterGame;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    MelonxInternalService.libraryEditing.addListener(_libraryActivityChanged);
    FrontendMediaGate.instance.addListener(_frontendGateChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_discover()));
  }

  // Discovery does not run while a game holds the frontend. Once it is
  // released, look again when the menu has been idle a moment; a new hold
  // cancels the wait.
  void _frontendGateChanged() {
    _afterGame?.cancel();
    _afterGame = null;
    if (!FrontendMediaGate.instance.blocked && mounted)
      _afterGame = Timer(const Duration(seconds: 15), () {
        _afterGame = null;
        if (!_busy) unawaited(_discover());
      });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_busy) unawaited(_discover());
  }

  Future<void> _discover({bool allowRuntimeLoad = false}) async {
    if (!mounted ||
        MelonxInternalService.libraryEditing.value ||
        StorageImportActivity.active)
      return;
    try {
      final recovery = MelonxInternalService.editLibrary(() async {
        await MelonxFileTransaction.recover(
          await MelonxInternalService.rootDirectory(),
        );
      });
      _recovering = recovery;
      try {
        await recovery;
      } finally {
        _recovering = null;
      }
      if (!mounted) return;
      final changed = await MelonxLibraryScanner.refresh(
        context.read<SqliteConfigProvider>(),
        allowRuntimeLoad: allowRuntimeLoad,
      );
      if (changed > 0 && mounted) await widget.onLibraryChanged();
    } catch (error) {
      LoggerService.instance.w('MeloNX discovery deferred: $error');
    }
  }

  String _text(String key) =>
      MelonxLibraryLocale.text(Localizations.localeOf(context), key);
  void _libraryActivityChanged() {
    if (mounted) setState(() {});
  }

  void _interaction(bool value) {
    _interacting = value;
    widget.onInteractionChanged?.call(value);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    MelonxInternalService.libraryEditing.removeListener(
      _libraryActivityChanged,
    );
    FrontendMediaGate.instance.removeListener(_frontendGateChanged);
    _afterGame?.cancel();
    if (_interacting) widget.onInteractionChanged?.call(false);
    super.dispose();
  }

  void _notice(String message) {
    if (mounted)
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
  }

  /// Nintendo Switch controller skins (docs/dolphin-skins.md): the same manager
  /// as the GameCube, Wii, PS2 and libretro consoles. Its choices go to
  /// `Config/Frontend/switch.json`, read by MeloNXSkinOverlay at the next launch.
  Future<void> _openSkins() async {
    _interaction(true);
    try {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const LibretroSkinManagerScreen(console: 'switch')),
      );
    } finally {
      if (mounted) _interaction(false);
    }
  }

  Future<void> _selected(String action) async {
    if (_busy) return;
    if (action == 'skins') {
      await _openSkins();
      return;
    }
    // Cheats & Enhancements and Mods of the selected game sit under its graphics.
    if (action == 'cheats' && widget.game != null && widget.system != null) {
      _interaction(true);
      try {
        await EnhancementsScreen.open(context, game: widget.game!, system: widget.system!, systemFolder: 'switch');
      } finally {
        if (mounted) _interaction(false);
      }
      return;
    }
    if (action == 'mods' && widget.titleId != null) {
      _interaction(true);
      try {
        await showDialog<void>(
          context: context,
          builder: (_) => MelonxModsDialog(titleId: widget.titleId!, gameName: widget.game?.name),
        );
      } finally {
        if (mounted) _interaction(false);
      }
      return;
    }
    // Switch profiles are their own dialog, which takes the launch gate itself
    // for the writes it makes.
    if (action == 'profiles') {
      _interaction(true);
      try {
        await showDialog<void>(
          context: context,
          builder: (_) => const MelonxProfilesDialog(),
        );
      } finally {
        if (mounted) _interaction(false);
      }
      return;
    }
    setState(() => _busy = true);
    try {
      // Recovery is short and owned by this menu. Do not race its launch gate.
      await _recovering;
      if (!mounted) return;
      final config = context.read<SqliteConfigProvider>();
      bool changed = false;
      bool discoverAfterImport = false;
      switch (action) {
        case 'games':
          changed = await _withImportProgress(
            (progress) => MelonxEmbeddedLibraryService.importGame(
              config,
              onProgress: progress,
            ),
          );
        case 'firmware':
          discoverAfterImport = true;
          changed = await MelonxEmbeddedLibraryService.importFirmware(
            install: (source) async {
              if (!mounted) return;
              final control = MelonxTransferControl();
              await runMelonxProgress(
                context,
                control,
                (progress) async {
                  final timer = Timer.periodic(
                    const Duration(milliseconds: 250),
                    (_) async {
                      try {
                        final phase = await MelonxInternalService.channel
                            .invokeMethod<int>('contentProgress');
                        if (mounted && !control.cancelled)
                          progress.value = MelonxProgress(switch (phase) {
                            2 => 'extracting',
                            3 => 'validating',
                            4 => 'installing',
                            _ => 'analyzing',
                          });
                      } catch (_) {
                        /* never invent a completed stage */
                      }
                    },
                  );
                  try {
                    await MelonxInternalService.content(
                      'installFirmware',
                      filePath: source.path,
                    );
                  } finally {
                    timer.cancel();
                  }
                },
                onCancel: () {
                  unawaited(
                    MelonxInternalService.channel
                        .invokeMethod<void>('cancelContent')
                        .catchError((Object _) {}),
                  );
                },
              );
            },
          );
        case 'keys':
          discoverAfterImport = true;
          final report = await MelonxEmbeddedLibraryService.importKeys();
          if (!mounted) return;
          await showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(_text('Import personal keys')),
              content: Text(
                [
                  for (final name in report.imported)
                    '${MelonxTransferLocale.text(ctx, 'imported')}: $name',
                  for (final item in report.refused.entries)
                    '${MelonxTransferLocale.text(ctx, 'rejected')}: ${item.key} — ${MelonxTransferLocale.text(ctx, item.value)}',
                  for (final item in report.ignored.entries)
                    '${item.key}: ${MelonxTransferLocale.text(ctx, 'keyExtras')} (${item.value})',
                  for (final item in report.invalidSizes.entries)
                    '${item.key}: ${MelonxTransferLocale.text(ctx, 'keyInvalidSizes')} (${item.value})',
                  if (report.prodMissing)
                    MelonxTransferLocale.text(ctx, 'requiredProd'),
                ].join('\n'),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(_text('Done')),
                ),
              ],
            ),
          );
          changed = report.imported.isNotEmpty;
        case 'saves':
          changed = await showMelonxTransfer(context, config, savesOnly: true);
        case 'migration':
          discoverAfterImport = true;
          changed = await showMelonxTransfer(context, config, savesOnly: false);
        case 'discover':
          await _discover(allowRuntimeLoad: true);
        case 'delete':
          await widget.onDelete?.call();
        case 'update':
        case 'dlc':
          final report = await _withImportProgress(
            (progress) => MelonxEmbeddedLibraryService.importAddon(
              // Playlist menus also receive the merely highlighted game.
              // Updates identify their own installed base from the NSP.
              action == 'dlc' ? widget.titleId : null,
              dlc: action == 'dlc',
              onProgress: progress,
            ),
          );
          if (mounted && !report.isEmpty) await _showAddonReport(report);
        case 'graphics':
          if (!mounted) return;
          await showDialog<void>(
            context: context,
            builder: (_) => _MelonxGraphicsDialog(gamePath: widget.gamePath!, titleId: widget.titleId),
          );
        case 'status':
          final status = await MelonxInternalService.content('firmwareInfo');
          if (!mounted) return;
          await showDialog<void>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text(_text('Engine status')),
              content: Text(
                '${_text('Firmware')}: ${status['firmware'] ?? '—'}\n${status['root'] ?? ''}',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(_text('Done')),
                ),
              ],
            ),
          );
      }
      if (changed && mounted) {
        final completedMessage = _text('Import completed');
        final onLibraryChanged = widget.onLibraryChanged;
        final messenger = ScaffoldMessenger.of(context);
        // Games are already committed to SQLite. Updates/DLC have no game-row
        // changes. Never wait for a whole-library SHA-256 scan to finish them.
        await onLibraryChanged();
        if (messenger.mounted) {
          messenger.showSnackBar(SnackBar(content: Text(completedMessage)));
        }
        if (discoverAfterImport && mounted) unawaited(_discover());
      }
    } catch (error, stack) {
      LoggerService.instance.e(
        'MeloNX library action failed: $error',
        error: error,
        stackTrace: stack,
      );
      if (mounted) {
        _notice(
          melonxFailureMessage(
            error,
            (key) => MelonxTransferLocale.text(context, key),
            folderFailure: (failure) =>
                LibraryLinkLocale.failure(context, failure),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _interaction(false);
      }
    }
  }

  Future<T> _withImportProgress<T>(
    Future<T> Function(MelonxImportObserver) operation,
  ) => runMelonxProgress(
    context,
    MelonxTransferControl(),
    (progress) => operation((state) {
      progress.value = MelonxProgress(
        state.phase,
        state.done,
        state.total,
        state.name.isEmpty
            ? ''
            : '${state.fileIndex} / ${state.fileCount} · ${state.name}',
      );
    }),
    cancellable: false,
  );

  Future<void> _showAddonReport(MelonxAddonReport report) => showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(
        report.refused.isEmpty
            ? _text('Import completed')
            : MelonxTransferLocale.text(ctx, 'importResults'),
      ),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Text(
            [
              '${MelonxTransferLocale.text(ctx, 'imported')}: ${report.imported.length}',
              for (final name in report.imported)
                report.targets.containsKey(name) ? '${report.targets[name]} — $name' : name,
              if (report.refused.isNotEmpty) ...[
                '${MelonxTransferLocale.text(ctx, 'rejected')}: ${report.refused.length}',
                // The stored reason may carry a detail (`copyFailed:<system
                // text>`): the same translation as every other failure.
                for (final entry in report.refused.entries)
                  '${entry.key}: ${melonxFailureMessage(FormatException(entry.value), (key) => MelonxTransferLocale.text(ctx, key))}',
              ],
            ].join('\n'),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(_text('Done')),
        ),
      ],
    ),
  );

  /// A section title of the menu (not selectable).
  PopupMenuEntry<String> _section(String title) => PopupMenuItem<String>(
    enabled: false,
    height: 28,
    child: Text(
      title.toUpperCase(),
      style: Theme.of(context).textTheme.labelSmall?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: 0.6,
        color: Theme.of(context).colorScheme.primary,
      ),
    ),
  );

  /// One entry: an icon and its label.
  PopupMenuEntry<String> _entry(String value, IconData icon, String label, {Key? key, bool destructive = false}) {
    final color = destructive ? Theme.of(context).colorScheme.error : null;
    return PopupMenuItem<String>(
      key: key,
      value: value,
      child: Row(
        children: [
          Icon(icon, size: 20, color: color),
          const SizedBox(width: 12),
          Expanded(child: Text(label, style: color == null ? null : TextStyle(color: color))),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform != TargetPlatform.iOS) {
      return const SizedBox.shrink();
    }
    final validTitle =
        widget.titleId != null &&
        RegExp(r'^[0-9a-fA-F]{16}$').hasMatch(widget.titleId!);
    return PlaylistImportButton(
      menuKey: const ValueKey('melonx-import-menu'),
      tooltip: _text('Import'),
      busy: _busy || MelonxInternalService.libraryEditing.value,
      embedded: widget.embedded,
      onOpened: () => _interaction(true),
      onCanceled: () => _interaction(false),
      onSelected: _selected,
      // Three short sections: this game (under its graphics, its cheats and
      // mods), what can be imported, and the engine's settings.
      items: (_) => [
        if (widget.gamePath != null || validTitle) ...[
          _section(MelonxModsLocale.text(context, 'sectionGame')),
          if (widget.gamePath != null)
            _entry('graphics', Icons.tune, _text('Game graphics')),
          if (widget.game != null && widget.system != null && widget.gamePath != null)
            _entry('cheats', Icons.auto_fix_high, EnhancementsLocale.text(context, EnhancementsLocale.title),
                key: const ValueKey('melonx-cheats')),
          if (validTitle)
            _entry('mods', Icons.extension_outlined, MelonxModsLocale.text(context, 'mods'),
                key: const ValueKey('melonx-mods')),
          if (validTitle) _entry('dlc', Icons.add_box_outlined, _text('Import DLC')),
          const PopupMenuDivider(),
        ],
        _section(MelonxModsLocale.text(context, 'sectionImport')),
        _entry('games', Icons.videogame_asset_outlined, _text('Import games')),
        _entry('update', Icons.system_update_alt, _text('Import update')),
        _entry('saves', Icons.save_outlined, MelonxTransferLocale.text(context, 'importSaves')),
        _entry('firmware', Icons.memory, _text('Import firmware')),
        _entry('keys', Icons.key_outlined, _text('Import personal keys')),
        _entry('migration', Icons.drive_file_move_outline, MelonxTransferLocale.text(context, 'migrate')),
        const PopupMenuDivider(),
        _section(MelonxModsLocale.text(context, 'sectionSettings')),
        _entry('skins', Icons.gamepad_outlined, LibretroLocale.text(context, 'skins'), key: const ValueKey('melonx-skins')),
        _entry('profiles', Icons.person_outline, SwitchOnlineLocale.text(context, 'profilesTitle'),
            key: const ValueKey('melonx-profiles')),
        _entry('discover', Icons.refresh, MelonxTransferLocale.text(context, 'rescan')),
        _entry('status', Icons.info_outline, _text('Engine status')),
        if (widget.onDelete != null)
          _entry('delete', Icons.delete_outline, _text('Delete'), destructive: true),
      ],
    );
  }
}

class _MelonxGraphicsDialog extends StatefulWidget {
  const _MelonxGraphicsDialog({required this.gamePath, this.titleId});
  final String gamePath;
  final String? titleId;
  @override
  State<_MelonxGraphicsDialog> createState() => _MelonxGraphicsDialogState();
}

class _MelonxGraphicsDialogState extends State<_MelonxGraphicsDialog> {
  Map<String, dynamic>? _settings;
  String? _titleId;
  String? _failure;
  String _text(String key) =>
      MelonxLibraryLocale.text(Localizations.localeOf(context), key);
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final settings = await MelonxInternalService.graphicsForGame(widget.gamePath);
      var titleId = widget.titleId;
      // Metadata is read only while editing; launches keep their one native preflight.
      try {
        final metadata = await MelonxInternalService.content('metadata', filePath: widget.gamePath);
        titleId = metadata['titleId'] as String?;
      } catch (_) {
        // Keep the row's editor escape hatch when metadata is unavailable.
      }
      if (mounted) setState(() { _settings = settings; _titleId = titleId; });
    } catch (error) {
      if (mounted) setState(() => _failure = error.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    return AlertDialog(
      title: Text(_text('Game graphics')),
      content: SizedBox(
        width: 360,
        child: settings == null
            ? Text(_failure ?? '…')
            : SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    DropdownButtonFormField<int>(
                      initialValue: settings['aspectRatio'] as int? ?? 1,
                      decoration: InputDecoration(labelText: _text('Screen format')),
                      items: [
                        for (final item in [(1, 'Original (16:9)'), (0, '4:3'), (2, '16:10'), (3, '21:9'), (4, '32:9'), (5, 'Stretch')])
                          DropdownMenuItem(value: item.$1, child: Text(_text(item.$2))),
                      ],
                      onChanged: (value) => setState(() => settings['aspectRatio'] = value),
                    ),
                    DropdownButtonFormField<String>(
                      initialValue: (settings['graphicsBackend'] as String?) == 'metal' ? 'metal' : 'vulkan',
                      decoration: InputDecoration(labelText: _text('Graphics engine')),
                      items: [
                        DropdownMenuItem(value: 'vulkan', child: Text(_text('MoltenVK (default)'))),
                        DropdownMenuItem(value: 'metal', child: Text(_text('Metal (experimental)'))),
                      ],
                      onChanged: (value) => setState(() => settings['graphicsBackend'] = value),
                    ),
                    Text(_text('MoltenVK remains the default and automatic fallback if Metal is unavailable.')),
                    SwitchListTile(
                      title: Text(_text('RAM graph')),
                      value: settings['showRamGraph'] as bool? ?? true,
                      onChanged: (value) => setState(() => settings['showRamGraph'] = value),
                    ),
                    Text(_text('Memory settings apply on the next launch.')),
                    if (_titleId?.toUpperCase() == '0100F7E00C70E000')
                      MelonxHogwartsGraphicsOptions(settings: settings, onChanged: () => setState(() {})),
                    if (_titleId?.toUpperCase() == '0100F7E00C70E000')
                      TextButton(
                        onPressed: () => showDialog<void>(context: context,
                          builder: (_) => MelonxUnrealProfileDialog(gamePath: widget.gamePath)),
                        child: Text(MelonxUnrealProfileLocale.text(context, 'title')),
                      ),
                    for (final item in [('donateMemory', 'Use RamDonor'), ('hostMemoryBudget', 'Track available memory'), ('textureRecompression', 'Texture recompression')])
                      SwitchListTile(
                        title: Text(_text(item.$2)),
                        value: settings[item.$1] as bool? ?? true,
                        onChanged: (value) => setState(() => settings[item.$1] = value),
                      ),
                    Text(_text('RamDonor lends memory through the bundled extension. If unavailable, RSwitch uses normal memory.')),
                    if (_failure != null) Text(_text('Settings could not be saved.')),
                    DropdownButtonFormField<double>(
                      initialValue: (settings['resolution'] as num? ?? 1)
                          .toDouble(),
                      decoration: InputDecoration(
                        labelText: _text('Resolution'),
                      ),
                      items: [
                        for (final scale in [0.5, 0.75, 1.0, 1.5, 2.0])
                          DropdownMenuItem(
                            value: scale,
                            child: Text('${scale}x'),
                          ),
                      ],
                      onChanged: (value) =>
                          setState(() => settings['resolution'] = value),
                    ),
                    for (final item in [
                      ('shaderCache', 'Shader cache', true),
                      ('asyncShaders', 'Async shaders', false),
                      ('vsync', 'VSync', true),
                      ('backendThreading', 'Backend threading', true),
                    ])
                      SwitchListTile(
                        title: Text(_text(item.$2)),
                        value: settings[item.$1] as bool? ?? item.$3,
                        onChanged: (value) =>
                            setState(() => settings[item.$1] = value),
                      ),
                    DropdownButtonFormField<String>(
                      initialValue: settings['filter'] as String? ?? 'bilinear',
                      decoration: InputDecoration(
                        labelText: _text('Scaling filter'),
                      ),
                      items: [
                        for (final filter in [
                          'bilinear',
                          'nearest',
                          'fsr',
                          'area',
                        ])
                          DropdownMenuItem(value: filter, child: Text(filter)),
                      ],
                      onChanged: (value) =>
                          setState(() => settings['filter'] = value),
                    ),
                  ],
                ),
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(_text('Cancel')),
        ),
        FilledButton(
          onPressed: settings == null
              ? null
              : () async {
                  try {
                    await MelonxInternalService.saveGraphics(
                      widget.gamePath,
                      settings,
                    );
                    if (context.mounted) Navigator.pop(context);
                  } catch (error) {
                    if (mounted) setState(() => _failure = error.toString());
                  }
                },
          child: Text(_text('Save')),
        ),
      ],
    );
  }
}
