import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/l10n/embedded_emulator_locale.dart';
import 'package:neostation/models/core_emulator_model.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/repositories/game_repository.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/utils/emulator_loader.dart';
import 'package:neostation/widgets/settings_rows.dart';
// DOLPHIN_ISOLATION_BEGIN: emulator_identity_imports
import 'package:neostation/services/dolphin_internal_v2_service.dart';
// DOLPHIN_ISOLATION_END: emulator_identity_imports
import 'package:neostation/l10n/libretro_locale.dart';
import 'package:neostation/services/libretro_core_catalog.dart';
import 'package:neostation/services/libretro_engine_choices.dart';
import 'package:neostation/services/libretro_internal_service.dart';
import 'package:neostation/screens/libretro/libretro_n64_metal_settings_screen.dart';
import 'package:neostation/services/mupen_metal_internal_service.dart';
import 'package:neostation/widgets/libretro_engine_panel.dart';
import 'package:neostation/widgets/armsx2_texture_panel.dart';
import 'package:neostation/screens/armsx2/armsx2_metal_settings_screen.dart';
import 'package:neostation/l10n/xenia_locale.dart';
import 'package:neostation/screens/xenia/xenia_settings_screen.dart';
import 'package:neostation/services/xenia_settings_service.dart';
import 'package:neostation/l10n/hinoki_locale.dart';
import 'package:neostation/screens/hinoki/hinoki_settings_screen.dart';
import 'package:neostation/utils/vita_title_extractor.dart';

/// Per-game emulator override tab for [GameSettingsDialog].
///
/// Lists the emulators available for the game's system.
///
/// On iOS, each supported system maps to one external emulator app, so the
/// generic 'System Default' pseudo-option is intentionally hidden.
class GameSettingsEmulatorTab extends StatefulWidget {
  final GameModel game;
  final SystemModel system;
  final bool isAllMode;
  final VoidCallback? onGameUpdated;

  const GameSettingsEmulatorTab({
    super.key,
    required this.game,
    required this.system,
    required this.isAllMode,
    this.onGameUpdated,
  });

  @override
  State<GameSettingsEmulatorTab> createState() =>
      GameSettingsEmulatorTabState();
}

class GameSettingsEmulatorTabState extends State<GameSettingsEmulatorTab> {
  static final _log = LoggerService.instance;
  // DOLPHIN_ISOLATION_BEGIN: emulator_identity_gate
  String get _systemFolder =>
      (widget.isAllMode && widget.game.systemFolderName != null
              ? widget.game.systemFolderName!
              : widget.system.folderName)
          .trim()
          .toLowerCase();

  String? get _iosEmbeddedEngineName {
    if (!Platform.isIOS) return null;
    if (DolphinInternalV2Service.isDolphinSystem(_systemFolder)) {
      return 'DolphiniOS';
    }
    return switch (_systemFolder) {
      'ps2' => 'ARMSX2',
      'ps3' => 'RPCS3',
      'switch' => 'RSwitch',
      'xbox360' => 'XeniOS',
      'switch2' => 'S2Arm',
      'vita' => 'Hinoki',
      _ => null,
    };
  }
  // DOLPHIN_ISOLATION_END: emulator_identity_gate

  // LIBRETRO_INTERNAL_BEGIN: core_choice
  /// Systems run by the embedded libretro engine offer their bundled cores;
  /// the choice is stored per game. The RetroArch app is no longer offered
  /// (Build 440): a game already set to it keeps that earlier setting, shown
  /// last, until a core is chosen (see [libretroEngineChoices]).
  bool get _isLibretroSystem =>
      LibretroInternalService.handlesSystem(_libretroSystemKey);

  /// Canonical system of the embedded engine: an alias folder (for instance
  /// 'n3ds' during a scan) must reach the same cores and stored choice as
  /// the launch does.
  String get _libretroSystemKey => widget.isAllMode
      ? _systemFolder
      : LibretroInternalService.systemKey(widget.system);
  List<String> _libretroChoices = const <String>[];
  String? _libretroChoice;

  /// False for a game whose file is not readable here (known only to the
  /// RetroArch app's library): it opens the RetroArch app, so the engine
  /// identity shows no embedded check for it.
  bool _libretroRomReadable = true;
  MupenMetalSettings _n64MetalSettings = MupenMetalSettings.defaults;
  bool _n64MetalAvailable = true;

  bool get _hasN64MetalEngine => Platform.isIOS && _libretroSystemKey == 'n64';

  bool get _n64MetalSelected =>
      _hasN64MetalEngine &&
      _n64MetalAvailable &&
      _n64MetalSettings.backend == N64EngineBackend.metalNative;

  /// The list is computed once per visit: after a game leaves the earlier
  /// RetroArch setting, its row stays until the tab is reopened, so the
  /// highlighted row does not jump and the change can be undone.
  Future<void> _loadLibretroChoices() async {
    final choice = await LibretroInternalService.coreChoiceFor(
      _libretroSystemKey,
      widget.game.romname,
    );
    final readable = await libretroRomReadable(widget.game.romPath);
    if (!mounted) return;
    setState(() {
      _libretroChoices = libretroEngineChoices(_libretroSystemKey, choice);
      _libretroChoice = choice;
      _libretroRomReadable = readable;
    });
  }

  Future<void> _loadN64MetalState() async {
    if (!_hasN64MetalEngine) return;
    try {
      final settings = await MupenMetalInternalService.loadSettings();
      final avail = await MupenMetalInternalService.availability();
      if (!mounted) return;
      setState(() {
        _n64MetalSettings = settings;
        _n64MetalAvailable = avail.available;
      });
    } catch (e) {
      _log.w('N64 Metal 4 state load failed: $e');
    }
  }

  Future<void> _selectN64MetalEngine() async {
    if (!_hasN64MetalEngine || !_n64MetalAvailable) return;
    final next = _n64MetalSettings.copyWith(
      backend: N64EngineBackend.metalNative,
    );
    setState(() {
      _selectedIndex = _libretroChoices.length;
      _n64MetalSettings = next;
    });
    try {
      await MupenMetalInternalService.saveSettings(next);
      widget.onGameUpdated?.call();
    } catch (e) {
      _log.e('N64 Metal 4 selection persistence failed: $e');
    }
  }

  Future<void> _openN64MetalSettings() async {
    if (!_hasN64MetalEngine) return;
    setState(() => _selectedIndex = _libretroChoices.length + 1);
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => const LibretroN64MetalSettingsScreen(),
      ),
    );
    await _loadN64MetalState();
  }

  Future<void> _setLibretroChoice(int index) async {
    if (_hasN64MetalEngine) {
      if (index == _libretroChoices.length) {
        await _selectN64MetalEngine();
        return;
      }
      if (index == _libretroChoices.length + 1) {
        await _openN64MetalSettings();
        return;
      }
    }
    if (index < 0 || index >= _libretroChoices.length) return;
    final stored = index == 0 ? null : _libretroChoices[index];
    final nextMetal =
        _hasN64MetalEngine &&
            _n64MetalSettings.backend != N64EngineBackend.libretro
        ? _n64MetalSettings.copyWith(backend: N64EngineBackend.libretro)
        : null;
    setState(() {
      _selectedIndex = index;
      _libretroChoice = stored;
      if (nextMetal != null) _n64MetalSettings = nextMetal;
    });
    try {
      if (nextMetal != null) {
        await MupenMetalInternalService.saveSettings(nextMetal);
      }
      await LibretroInternalService.setCoreChoice(
        _libretroSystemKey,
        widget.game.romname,
        stored,
      );
      widget.onGameUpdated?.call();
    } catch (e) {
      _log.e('Libretro core choice persistence failed: $e');
    }
  }

  String _libretroLabel(BuildContext context, int index) {
    final id = _libretroChoices[index];
    if (id == LibretroInternalService.retroArchChoice) {
      return LibretroLocale.text(context, 'externalRetroArch');
    }
    final name = LibretroCoreCatalog.cores[id]?.displayName ?? id;
    return index == 0
        ? LibretroLocale.formatContext(context, 'coreDefault', {'core': name})
        : name;
  }

  bool _libretroActive(int index) {
    if (_n64MetalSelected) return false;
    if (index == 0) {
      return _libretroChoice == null ||
          !_libretroChoices.contains(_libretroChoice);
    }
    return _libretroChoices[index] == _libretroChoice;
  }

  Widget _buildLibretroChoices(BuildContext context) {
    return SingleChildScrollView(
      controller: _scrollController,
      padding: EdgeInsets.all(12.r),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Same identity as the other embedded engines; not a navigable row,
          // so the row indices below still map one to one to the choices.
          LibretroEngineIdentityTile(
            systemKey: _libretroSystemKey,
            active: libretroRunsEmbedded(
              romReadable: _libretroRomReadable,
              stored: _libretroChoice,
            ),
          ),
          Padding(
            padding: EdgeInsets.only(left: 4.r, bottom: 4.r),
            child: Text(
              LibretroLocale.text(context, 'engineSection'),
              style: TextStyle(
                fontSize: 11.r,
                fontWeight: FontWeight.w600,
                color: Theme.of(
                  context,
                ).colorScheme.onSurface.withValues(alpha: 0.6),
              ),
            ),
          ),
          for (var index = 0; index < _libretroChoices.length; index++)
            EmulatorRow(
              key: _itemKey(index),
              isSelected: _selectedIndex == index,
              label: _libretroLabel(context, index),
              isActive: _libretroActive(index),
              onTap: () {
                SfxService().playNavSound();
                _setLibretroChoice(index);
              },
            ),
          if (_hasN64MetalEngine) ...[
            EmulatorRow(
              key: _itemKey(_libretroChoices.length),
              isSelected: _selectedIndex == _libretroChoices.length,
              label: LibretroLocale.text(
                context,
                _n64MetalAvailable ? 'n64MetalChoice' : 'n64MetalUnavailable',
              ),
              isActive: _n64MetalSelected,
              onTap: () {
                SfxService().playNavSound();
                _selectN64MetalEngine();
              },
            ),
            EmulatorRow(
              key: _itemKey(_libretroChoices.length + 1),
              isSelected: _selectedIndex == _libretroChoices.length + 1,
              label: LibretroLocale.text(context, 'engineN64Metal'),
              isActive: false,
              onTap: () {
                SfxService().playNavSound();
                _openN64MetalSettings();
              },
            ),
          ],
        ],
      ),
    );
  }
  // LIBRETRO_INTERNAL_END: core_choice

  List<CoreEmulatorModel> _availableEmulators = [];
  int _selectedIndex = 0;

  /// Tracks the active emulator override. Uses a sentinel to differentiate
  /// between 'not yet loaded' and 'explicit null' (system default).
  Object? _activeEmulatorId = _sentinel;
  static const Object _sentinel = Object();

  final ScrollController _scrollController = ScrollController();
  final Map<int, GlobalKey> _itemKeys = {};

  GlobalKey _itemKey(int navIndex) =>
      _itemKeys.putIfAbsent(navIndex, () => GlobalKey());

  String? get _resolvedEmulatorId => identical(_activeEmulatorId, _sentinel)
      ? widget.game.emulatorName
      : _activeEmulatorId as String?;

  // ARMSX2_HD_TEXTURES_BEGIN: Build 485, HD texture packs of a PS2 game.
  bool get _hasArmsx2MetalSettings => _iosEmbeddedEngineName == 'ARMSX2';

  /// A physical PS2 image (the retired armsx2:// rows have no file).
  bool get _hasTexturePanel =>
      _iosEmbeddedEngineName == 'ARMSX2' &&
      (widget.game.romPath?.startsWith('/') ?? false);
  final GlobalKey<Armsx2TexturePanelState> _texturePanelKey =
      GlobalKey<Armsx2TexturePanelState>();
  int get _textureRows => _texturePanelKey.currentState?.rows.length ?? 0;

  Future<void> _openArmsx2MetalSettings() async {
    await Armsx2MetalSettingsScreen.open(context);
  }
  // ARMSX2_HD_TEXTURES_END

  // XENIA_INTERNAL_BEGIN: per-game settings entry
  bool get _hasXeniaSettings =>
      _iosEmbeddedEngineName == 'XeniOS' && widget.game.romPath != null;

  Future<void> _openXeniaSettings() async {
    final romPath = widget.game.romPath;
    if (romPath == null) return;
    final gameKey = await XeniaSettingsService.gameKeyForFile(romPath);
    if (!mounted) return;
    await XeniaSettingsScreen.open(
      context,
      gameKey: gameKey,
      gameTitle: widget.game.name,
    );
  }
  // XENIA_INTERNAL_END

  // HINOKI_INTERNAL_BEGIN: per-game settings entry
  bool get _hasHinokiSettings =>
      _iosEmbeddedEngineName == 'Hinoki' && widget.game.romPath != null;

  Future<void> _openHinokiSettings() async {
    final romPath = widget.game.romPath;
    if (romPath == null) return;
    final titleId = romPath.toLowerCase().endsWith('.psvita')
        ? await VitaTitleExtractor.extractTitleId(romPath)
        : null;
    if (!mounted) return;
    await HinokiSettingsScreen.open(
      context,
      gameKey: titleId != null && titleId.isNotEmpty ? 'title:$titleId' : romPath,
      title: widget.game.name,
    );
  }
  // HINOKI_INTERNAL_END

  int get _totalItems {
    if (_hasXeniaSettings) return 1;
    if (_hasHinokiSettings) return 1;
    if (_hasArmsx2MetalSettings) {
      return 1 + (_hasTexturePanel ? _textureRows : 0);
    }
    if (_isLibretroSystem) {
      return _libretroChoices.length + (_hasN64MetalEngine ? 2 : 0);
    }
    if (_availableEmulators.isEmpty) return 0;
    // iOS exposes exactly one supported external emulator app per system
    // (RetroArch, MeloNX or ARMSX2). Do not add the desktop-style
    // "System Default" pseudo-option there; it only creates confusion.
    return Platform.isIOS
        ? _availableEmulators.length
        : 1 + _availableEmulators.length;
  }

  @override
  void initState() {
    super.initState();
    _loadEmulators();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadEmulators() async {
    // DOLPHIN_ISOLATION_BEGIN: embedded_emulator_availability
    if (_iosEmbeddedEngineName != null) return;
    // DOLPHIN_ISOLATION_END: embedded_emulator_availability
    if (_isLibretroSystem) {
      await _loadLibretroChoices();
      await _loadN64MetalState();
      return;
    }
    final emulators = await loadEmulatorsForSystem(widget.system);
    if (mounted) setState(() => _availableEmulators = emulators);
  }

  void moveUp() {
    if (_totalItems == 0) return;
    setState(
      () => _selectedIndex = (_selectedIndex - 1).clamp(0, _totalItems - 1),
    );
    _scrollToSelectedItem();
  }

  void moveDown() {
    if (_totalItems == 0) return;
    setState(
      () => _selectedIndex = (_selectedIndex + 1).clamp(0, _totalItems - 1),
    );
    _scrollToSelectedItem();
  }

  void trigger() {
    if (_totalItems == 0) return;

    if (_hasXeniaSettings) {
      _openXeniaSettings();
      return;
    }
    if (_hasHinokiSettings) {
      _openHinokiSettings();
      return;
    }

    if (_hasArmsx2MetalSettings) {
      if (_selectedIndex == 0) {
        _openArmsx2MetalSettings();
        return;
      }
      if (_hasTexturePanel) {
        _texturePanelKey.currentState?.activateRow(_selectedIndex - 1);
      }
      return;
    }

    if (_isLibretroSystem) {
      _setLibretroChoice(_selectedIndex);
      return;
    }

    if (Platform.isIOS) {
      final emulator = _availableEmulators[_selectedIndex];
      if (!emulator.isInstalled) return;
      _setEmulatorOverride(emulator);
      return;
    }

    if (_selectedIndex == 0) {
      _setEmulatorOverride(null);
      return;
    }
    final emulator = _availableEmulators[_selectedIndex - 1];
    if (!emulator.isInstalled) return;
    _setEmulatorOverride(emulator);
  }

  void _scrollToSelectedItem() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final key = _itemKeys[_selectedIndex];
      if (key?.currentContext != null) {
        Scrollable.ensureVisible(
          key!.currentContext!,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
          alignment: 0.5,
        );
      }
    });
  }

  /// Persists a manual emulator override for this specific game.
  Future<void> _setEmulatorOverride(CoreEmulatorModel? emulator) async {
    // Optimistic update: reflect changes in UI immediately.
    if (mounted) setState(() => _activeEmulatorId = emulator?.uniqueId);
    try {
      final targetSystemFolder =
          widget.isAllMode && widget.game.systemFolderName != null
          ? widget.game.systemFolderName!
          : widget.system.folderName;
      await GameRepository.setEmulatorOverride(
        targetSystemFolder,
        widget.game.romname,
        emulator?.uniqueId,
        emulator?.osId,
      );
      widget.onGameUpdated?.call();
    } catch (e) {
      _log.e('Emulator override persistence failed: $e');
      // Rollback: revert UI state on failure.
      if (mounted) {
        setState(() => _activeEmulatorId = widget.game.emulatorName);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Embedded iOS engines share the same identity architecture as RPCS3:
    // one in-process product, with no external-app or RetroArch selector.
    final embeddedEngine = _iosEmbeddedEngineName;
    if (embeddedEngine != null) {
      final identity = ListTile(
        leading: const Icon(Symbols.sports_esports_rounded),
        title: Text(embeddedEngine),
        subtitle: Text(EmbeddedEmulatorLocale.integrated(context)),
        trailing: Icon(
          Icons.check_circle,
          color: Theme.of(context).colorScheme.primary,
        ),
      );
      if (_hasHinokiSettings) {
        return Padding(
          padding: EdgeInsets.all(12.r),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              EmulatorRow(
                key: const ValueKey('hinoki-game-settings'),
                isSelected: _selectedIndex == 0,
                label: HinokiLocale.text(context, 'gameSettings'),
                isActive: false,
                onTap: () {
                  SfxService().playNavSound();
                  _openHinokiSettings();
                },
              ),
            ],
          ),
        );
      }
      if (_hasXeniaSettings) {
        return Padding(
          padding: EdgeInsets.all(12.r),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              identity,
              EmulatorRow(
                key: const ValueKey('xenia-game-settings'),
                isSelected: _selectedIndex == 0,
                label: XeniaLocale.text(context, 'gameSettings'),
                isActive: false,
                onTap: () {
                  SfxService().playNavSound();
                  _openXeniaSettings();
                },
              ),
            ],
          ),
        );
      }
      if (_hasArmsx2MetalSettings) {
        final isFr = Localizations.localeOf(context)
            .languageCode
            .toLowerCase()
            .startsWith('fr');
        return SingleChildScrollView(
          controller: _scrollController,
          padding: EdgeInsets.all(12.r),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              identity,
              EmulatorRow(
                key: const ValueKey('armsx2-metal-settings'),
                isSelected: _selectedIndex == 0,
                label: isFr
                    ? 'Paramètres Metal & Vulkan'
                    : 'Metal & Vulkan Settings',
                isActive: false,
                onTap: () {
                  SfxService().playNavSound();
                  _openArmsx2MetalSettings();
                },
              ),
              if (_hasTexturePanel)
                Armsx2TexturePanel(
                  key: _texturePanelKey,
                  gamePath: widget.game.romPath!,
                  selectedRow: _selectedIndex - 1,
                  onRowsChanged: () {
                    if (!mounted) return;
                    setState(() {
                      final total = 1 + _textureRows;
                      _selectedIndex = _selectedIndex.clamp(0, total - 1);
                    });
                  },
                ),
            ],
          ),
        );
      }
      return Padding(padding: EdgeInsets.all(12.r), child: identity);
    }
    // DOLPHIN_ISOLATION_END: embedded_emulator_label
    if (_isLibretroSystem) return _buildLibretroChoices(context);
    if (_availableEmulators.isEmpty) {
      return Center(
        child: Text(
          AppLocale.noEmulator.getString(context),
          style: TextStyle(
            fontSize: 12.r,
            color: Theme.of(
              context,
            ).colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
      );
    }

    return SingleChildScrollView(
      controller: _scrollController,
      padding: EdgeInsets.all(12.r),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: EdgeInsets.only(left: 4.r, bottom: 4.r),
            child: Row(
              children: [
                Icon(
                  Symbols.sports_esports_rounded,
                  size: 12.r,
                  color: Theme.of(
                    context,
                  ).colorScheme.onSurface.withValues(alpha: 0.6),
                ),
                SizedBox(width: 4.r),
                Text(
                  AppLocale.emulator.getString(context),
                  style: TextStyle(
                    fontSize: 11.r,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(
                      context,
                    ).colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
                ),
              ],
            ),
          ),
          // Keep the generic "System Default" choice on platforms where
          // multiple emulator/core choices are meaningful. On iOS there is one
          // supported external app per system, so show only that real emulator.
          if (!Platform.isIOS)
            EmulatorRow(
              key: _itemKey(0),
              isSelected: _selectedIndex == 0,
              label: AppLocale.systemDefault.getString(context),
              isActive:
                  _resolvedEmulatorId == null ||
                  !_availableEmulators.any(
                    (e) => e.uniqueId == _resolvedEmulatorId,
                  ),
              onTap: () {
                SfxService().playNavSound();
                setState(() => _selectedIndex = 0);
                _setEmulatorOverride(null);
              },
            ),
          // Individual Emulator Options.
          ..._availableEmulators.asMap().entries.map((entry) {
            final i = entry.key;
            final e = entry.value;
            final navIndex = Platform.isIOS ? i : i + 1;
            final hasKnownOverride = _availableEmulators.any(
              (candidate) => candidate.uniqueId == _resolvedEmulatorId,
            );
            return EmulatorRow(
              key: _itemKey(navIndex),
              isSelected: _selectedIndex == navIndex,
              label: e.name,
              isActive: Platform.isIOS
                  ? (!hasKnownOverride || _resolvedEmulatorId == e.uniqueId)
                  : _resolvedEmulatorId == e.uniqueId,
              onTap: () {
                SfxService().playNavSound();
                setState(() => _selectedIndex = navIndex);
                _setEmulatorOverride(e);
              },
              emulator: e,
            );
          }),
        ],
      ),
    );
  }
}
