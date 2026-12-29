import 'playlist_import_button.dart';
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../l10n/console_manager_locale.dart';
import '../l10n/libretro_locale.dart';
import '../l10n/texture_catalog_locale.dart';
import '../services/azahar_metal_internal_service.dart';
import '../services/embedded_engine_policy.dart';
import '../services/home_music_service.dart';
import '../services/libretro_3ds_system_data_service.dart';
import '../services/libretro_core_option_store.dart';
import '../services/texture_catalog_service.dart';
import '../models/game_model.dart';
import '../models/system_model.dart';
import '../screens/libretro/libretro_library_actions.dart';
import '../screens/libretro/libretro_n64_metal_settings_screen.dart';
import '../screens/libretro/libretro_netplay_screen.dart';
import '../screens/libretro/libretro_skin_manager_screen.dart';
import '../services/libretro_core_catalog.dart';
import '../services/libretro_internal_service.dart';
import 'libretro_3ds_import_route.dart';

/// Embedded console whose system data has its own import
/// ([openLibretro3dsImport]).
const String _console3ds = '3ds';
const String _consoleN64 = 'n64';
const String _miiMakerDisplayName = 'Mii Maker';

/// Import button of the playlists run by the embedded libretro engine: the
/// same floating button and tab action as the other embedded engines. Its
/// menu also opens the skins of the playlist's console.
class LibretroInternalPlaylistActions extends StatefulWidget {
  const LibretroInternalPlaylistActions({
    super.key,
    required this.system,
    required this.onLibraryChanged,
    this.onInteractionChanged,
    this.libraryFolders,
    this.embedded = false,
    this.copyRetroArch,
    this.open3dsImport,
    this.boot3dsMiiMaker,
    this.gamesProvider,
    this.selectedGameProvider,
    this.openNetplay,
  });

  /// System of the playlist. A copy named after an alias folder during a
  /// scan (folder "n3ds" of the 3DS) imports games and opens skins as its
  /// bound system, like its launches.
  final SystemModel system;

  /// Canonical catalog key of [system] ([LibretroInternalService.systemKey]),
  /// also the console folder its games are imported into.
  String get systemFolder => LibretroInternalService.systemKey(system);

  /// Called after games were imported, with the outcome (it names
  /// NeoStation's `roms` folder when that folder received them because no
  /// library folder was registered).
  final Future<void> Function(LibretroImportResult result) onLibraryChanged;

  /// The registered library folders (the configuration's ROM folders): the
  /// games go to one of them, chosen by the user when there are several.
  final List<String> Function()? libraryFolders;
  final ValueChanged<bool>? onInteractionChanged;
  final bool embedded;

  /// RetroArch copy to run (tests); [LibretroInternalService.copyRetroArchData]
  /// by default.
  final Future<LibretroRetroArchCopy?> Function()? copyRetroArch;

  /// Opens the Nintendo 3DS system data import (tests);
  /// [openLibretro3dsImport] by default.
  final Future<void> Function(BuildContext context)? open3dsImport;

  /// Boots the installed Nintendo 3DS Mii Maker system application (tests);
  /// resolves and launches `00040010` from the 3DS NAND by default.
  final Future<void> Function(BuildContext context)? boot3dsMiiMaker;

  /// Games currently loaded in the playlist, passed to [LibretroNetplayScreen].
  final List<GameModel> Function()? gamesProvider;

  /// Currently selected game in the playlist (default for Netplay host tab).
  final GameModel? Function()? selectedGameProvider;

  /// Opens the Netplay hub (tests); pushes [LibretroNetplayScreen] by default.
  final Future<void> Function(BuildContext context)? openNetplay;

  @override
  State<LibretroInternalPlaylistActions> createState() =>
      _LibretroInternalPlaylistActionsState();
}

class _LibretroInternalPlaylistActionsState
    extends State<LibretroInternalPlaylistActions> {
  bool _busy = false;

  String _t(String key) => LibretroLocale.text(context, key);
  String _f(String key, Map<String, Object?> values) =>
      LibretroLocale.formatContext(context, key, values);

  void _interaction(bool active) => widget.onInteractionChanged?.call(active);

  /// Embedded console of the playlist (skins belong to the console, not to
  /// the folder); null when the folder is not bound to one.
  String? get _console => LibretroCoreCatalog.bindingFor(widget.systemFolder)?.console;

  Future<void> _openSkins() async {
    final console = _console;
    _interaction(true);
    try {
      if (console == null) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => LibretroSkinManagerScreen(console: console),
        ),
      );
    } finally {
      if (mounted) _interaction(false);
    }
  }

  Future<void> _openN64MetalSettings() async {
    if (_console != _consoleN64) return;
    _interaction(true);
    try {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => const LibretroN64MetalSettingsScreen(),
        ),
      );
    } finally {
      if (mounted) _interaction(false);
    }
  }

  Future<void> _openNetplay() async {
    if (_console == null) return;
    _interaction(true);
    try {
      final override = widget.openNetplay;
      if (override != null) {
        await override(context);
        return;
      }
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => LibretroNetplayScreen(
            system: widget.system,
            games: widget.gamesProvider?.call() ?? const <GameModel>[],
            initialGame: widget.selectedGameProvider?.call(),
          ),
        ),
      );
    } finally {
      if (mounted) _interaction(false);
    }
  }

  void _notice(String message, {SnackBarAction? action}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message), action: action));
  }

  /// The Nintendo 3DS system data import (BIOS, NAND, console files): its
  /// page opens with the import assistant started.
  Future<void> _open3dsImport() async {
    _interaction(true);
    try {
      await (widget.open3dsImport ?? openLibretro3dsImport)(context);
    } finally {
      if (mounted) _interaction(false);
    }
  }

  /// Boots Nintendo 3DS Mii Maker (`00040010`) from the imported NAND so the
  /// player can create or edit Miis stored in `Saves/Azahar/Azahar`.
  Future<void> _boot3dsMiiMaker() async {
    final override = widget.boot3dsMiiMaker;
    if (override != null) {
      _interaction(true);
      try {
        await override(context);
      } finally {
        if (mounted) _interaction(false);
      }
      return;
    }
    setState(() => _busy = true);
    _interaction(true);
    try {
      final policy = EmbeddedEnginePolicy.instance;
      await policy.load();
      final allowed = await policy.allowsSystem(widget.system);
      if (!mounted) return;
      if (!allowed) {
        _notice(
          ConsoleManagerLocale.format(
            Localizations.localeOf(context),
            ConsoleManagerLocale.launchEngineOff,
            <String, Object?>{'console': widget.system.realName},
          ),
        );
        return;
      }
      String? preferredRegion;
      try {
        final options = await LibretroCoreOptionStore().read(
          LibretroCoreOptionStore.azaharLibraryName,
        );
        preferredRegion = options['citra_region_value'];
      } catch (_) {
        preferredRegion = null;
      }
      final appPath = await Libretro3dsSystemDataService().resolveMiiMakerAppPath(
        preferredRegion: preferredRegion,
      );
      if (!mounted) return;
      if (appPath == null) {
        _notice(
          _t('boot3dsMiiMakerMissing'),
          action: SnackBarAction(
            label: _t('system3dsImport'),
            onPressed: () => unawaited(_open3dsImport()),
          ),
        );
        return;
      }
      final locale = Localizations.localeOf(context);
      final miiMakerGame = GameModel(
        romname: 'mii_maker.app',
        realname: _miiMakerDisplayName,
        name: _miiMakerDisplayName,
        year: '',
        developer: '',
        publisher: '',
        genre: '',
        players: '',
        rating: 0,
        romPath: appPath,
        systemId: widget.system.id,
        systemFolderName: widget.system.folderName,
        systemRealName: widget.system.realName,
      );
      final useMetal = await AzaharMetalInternalService.shouldLaunchMetalNative(
        widget.system,
      );
      if (!mounted) return;
      if (useMetal) {
        final outcome = await HomeMusicService().holdForSideSession(
          launch: () => AzaharMetalInternalService.launch(
            system: widget.system,
            game: miiMakerGame,
            locale: locale,
          ),
          started: (result) => result.success,
          ended: () => HomeMusicService.embeddedSessionEnded(
            AzaharMetalInternalService.sessionExecutable,
          ),
        );
        if (!outcome.success && mounted) {
          final detail = (outcome.errorMessage ?? '').trim();
          _notice(
            detail.isNotEmpty
                ? '${_t('boot3dsMiiMakerFailed')}\n$detail'
                : _t('boot3dsMiiMakerFailed'),
          );
        }
      } else {
        final outcome = await HomeMusicService().holdForSideSession(
          launch: () => LibretroInternalService.launch(
            system: widget.system,
            game: miiMakerGame,
            locale: locale,
          ),
          started: (result) => result.success,
          ended: () =>
              HomeMusicService.embeddedSessionEnded('ios_libretro_internal'),
        );
        if (!outcome.success && mounted) {
          final detail = outcome.technicalDetails.trim();
          _notice(
            detail.isNotEmpty
                ? '${_t('boot3dsMiiMakerFailed')}\n$detail'
                : _t('boot3dsMiiMakerFailed'),
          );
        }
      }
    } catch (error) {
      if (mounted) {
        _notice(
          LibretroImportMessages.failure(Localizations.localeOf(context), error),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _interaction(false);
      }
    }
  }

  // Build 486: the console's HD textures page (PSP, 3DS; N64 since its catalogue).
  Future<void> _openTextures() async {
    _interaction(true);
    try {
      final opened = await TextureCatalogService.openConsole(widget.system.folderName, consoleKey: widget.systemFolder);
      if (!opened && mounted) _notice(TextureCatalogLocale.text(Localizations.localeOf(context), 'openFailed'));
    } finally {
      if (mounted) _interaction(false);
    }
  }

  Future<void> _selected(String action) async {
    if (_busy) return;
    if (action == 'netplay') {
      await _openNetplay();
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
    if (action == 'metalN64') {
      await _openN64MetalSettings();
      return;
    }
    if (action == 'system3ds') {
      await _open3dsImport();
      return;
    }
    if (action == 'boot3dsMiiMaker') {
      await _boot3dsMiiMaker();
      return;
    }
    setState(() => _busy = true);
    _interaction(true);
    try {
      if (action == 'games') {
        final destination = await chooseLibretroImportDestination(
          context,
          systemFolder: widget.systemFolder,
          registeredRoots: widget.libraryFolders?.call() ?? const <String>[],
          folderAliases: <String>[widget.system.folderName, ...widget.system.folders],
        );
        if (destination.unavailable) {
          _notice(_t('importLibraryUnavailable'));
          return;
        }
        if (destination.cancelled || !mounted) return;
        final result = await LibretroInternalService.importGamesForSystem(
          widget.system,
          library: destination.library,
        );
        if (result.imported > 0) {
          await widget.onLibraryChanged(result);
          _notice(_f('gamesImported', {'count': result.imported}));
        }
        if (result.alreadyPresent > 0) _notice(_f('importAlreadyPresent', {'count': result.alreadyPresent}));
        if (!mounted) return;
        for (final notice in LibretroImportMessages.forImport(Localizations.localeOf(context), result)) {
          _notice(notice);
        }
      } else if (action == 'retroarch') {
        final copied = await (widget.copyRetroArch ?? LibretroInternalService.copyRetroArchData)();
        if (copied == null) return;
        if (copied.total == 0 && copied.emulator3dsFolder) {
          // An Azahar, Citra or Lime3DS folder: its system data has its own
          // import, one touch away.
          _notice(
            _t('retroArch3dsFolder'),
            action: SnackBarAction(label: _t('system3dsImport'), onPressed: () => unawaited(_open3dsImport())),
          );
          return;
        }
        if (!mounted) return;
        _notice(LibretroImportMessages.forRetroArch(Localizations.localeOf(context), copied));
      }
    } catch (error) {
      if (mounted) _notice(LibretroImportMessages.failure(Localizations.localeOf(context), error));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _interaction(false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // The embedded engine runs on iOS only (the platform Flutter reports, so
    // a widget test can stand in for an iPhone).
    if (defaultTargetPlatform != TargetPlatform.iOS)
      return const SizedBox.shrink();
    return PlaylistImportButton(
      menuKey: const ValueKey('libretro-internal-import-menu'),
      tooltip: _t('importMenu'),
      busy: _busy,
      embedded: widget.embedded,
      onOpened: () => _interaction(true),
      onCanceled: () => _interaction(false),
      onSelected: _selected,
      items: (context) => [
        PopupMenuItem(value: 'games', child: Text(_t('importGames'))),
        // The 3DS reads its BIOS and system files from its own import
        // (Azahar, Citra, Lime3DS user folder, GodMode9 dump, ZIP).
        if (_console == _console3ds)
          PopupMenuItem(value: 'system3ds', child: Text(_t('import3dsSystem'))),
        if (_console == _console3ds)
          PopupMenuItem(
            value: 'boot3dsMiiMaker',
            child: Text(_t('boot3dsMiiMaker')),
          ),
        PopupMenuItem(value: 'retroarch', child: Text(_t('importRetroArch'))),
        if (_console != null)
          PopupMenuItem(
            value: 'netplay',
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Image.asset(
                  LibretroNetplayScreen.iconAsset,
                  width: 20,
                  height: 20,
                  color: Theme.of(context).colorScheme.onSurface,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) =>
                      const Icon(Icons.language_rounded, size: 20),
                ),
                const SizedBox(width: 10),
                Flexible(child: Text(_t('netplay'))),
              ],
            ),
          ),
        if (_console != null)
          PopupMenuItem(value: 'skins', child: Text(_t('skins'))),
        if (_console == _consoleN64)
          PopupMenuItem(value: 'metalN64', child: Text(_t('engineN64Metal'))),
        if (TextureCatalogService.supports(widget.systemFolder))
          PopupMenuItem(
            value: 'textures',
            child: Text(
              TextureCatalogLocale.text(
                Localizations.localeOf(context),
                'menuTitle',
              ),
            ),
          ),
      ],
    );
  }
}
