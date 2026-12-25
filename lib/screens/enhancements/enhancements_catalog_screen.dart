import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../l10n/enhancements_locale.dart';
import '../../services/catalogue_update_service.dart';
import '../../services/enhancements/enhancement_catalog.dart';
import '../../services/enhancements/enhancement_models.dart';
import '../../services/enhancements/enhancement_service.dart';
import '../../services/enhancements/enhancement_store.dart';
import '../../services/gamepad/gamepad_navigation_manager.dart';
import '../../services/libretro_skin_service.dart';
import '../../services/logger_service.dart';
import '../../services/sfx_service.dart';
import '../../services/texture_catalog_service.dart';
import '../../utils/gamepad_nav.dart';
import '../../widgets/confirm_action_dialog.dart';
import '../../widgets/custom_notification.dart';
import '../../widgets/glass/glass.dart';
import '../libretro/libretro_skin_catalog_screen.dart';

enum _HubTab { overview, textures, skins, sources }

/// Settings › Tools › Unified Catalogs Hub (Cheats & Enhancements, HD Textures,
/// Unified Cheats v2, Skins & Overlays, Shaders, S2Arm PSO): live revisions,
/// one-tap sync, console launchers, searchable sources and every game RewindBox
/// changed, each restorable to its original configuration.
class EnhancementsCatalogScreen extends StatefulWidget {
  const EnhancementsCatalogScreen({super.key, this.service, this.loadRevisions});

  final EnhancementService? service;
  final Future<Map<UpdatableCatalogue, CatalogueRevision>> Function()? loadRevisions;

  static const String gamepadLayer = 'enhancements_catalog_screen';

  @override
  State<EnhancementsCatalogScreen> createState() => _EnhancementsCatalogScreenState();
}

class _Action {
  const _Action(this.key, this.run);
  final String key;
  final VoidCallback? run;
}

class _EnhancementsCatalogScreenState extends State<EnhancementsCatalogScreen> {
  static final _log = LoggerService.instance;

  static const _hdConsoles = <({String folder, String label})>[
    (folder: 'ps2', label: 'PlayStation 2 (ARMSX2)'),
    (folder: 'gc', label: 'GameCube (Dolphin)'),
    (folder: 'wii', label: 'Wii (Dolphin)'),
    (folder: 'psp', label: 'PSP (PPSSPP)'),
    (folder: '3ds', label: 'Nintendo 3DS (Azahar)'),
    (folder: 'ps1', label: 'PlayStation 1 (Beetle HW)'),
    (folder: 'n64', label: 'Nintendo 64 (Mupen64Plus)'),
    (folder: 'nes', label: 'NES (Mesen)'),
  ];

  static const _skinConsoles = <({String console, String label})>[
    (console: 'gba', label: 'Game Boy Advance'),
    (console: 'nds', label: 'Nintendo DS'),
    (console: '3ds', label: 'Nintendo 3DS'),
    (console: 'snes', label: 'Super Nintendo'),
    (console: 'nes', label: 'NES'),
    (console: 'gb', label: 'Game Boy'),
    (console: 'gbc', label: 'Game Boy Color'),
    (console: 'n64', label: 'Nintendo 64'),
    (console: 'psx', label: 'PlayStation 1'),
    (console: 'psp', label: 'PSP'),
    (console: 'gc', label: 'GameCube'),
    (console: 'wii', label: 'Wii'),
    (console: 'md', label: 'Mega Drive / Genesis'),
    (console: 'arcade', label: 'Arcade'),
  ];

  late final EnhancementService _service = widget.service ?? EnhancementService.instance;
  late final GamepadNavigation _gamepadNav;
  final ScrollController _scroll = ScrollController();
  final TextEditingController _sourceSearch = TextEditingController();
  final TextEditingController _gameSearch = TextEditingController();
  final Map<String, GlobalKey> _keys = {};

  _HubTab _tab = _HubTab.overview;
  EnhancementIndex? _index;
  Map<UpdatableCatalogue, CatalogueRevision> _revisions = const {};
  List<EnhancementGameState> _games = const [];
  int _cacheBytes = 0;
  String _sourceQuery = '';
  String _gameQuery = '';
  bool _busy = false;
  int _focus = 0;
  List<_Action> _actions = const [];

  String _t(String key) => EnhancementsLocale.text(context, key);

  @override
  void initState() {
    super.initState();
    _gamepadNav = GamepadNavigation(
      onNavigateUp: () => _move(-1),
      onNavigateDown: () => _move(1),
      onNavigateLeft: () => _cycleTab(-1),
      onNavigateRight: () => _cycleTab(1),
      onPreviousTab: () => _cycleTab(-1),
      onNextTab: () => _cycleTab(1),
      onSelectItem: () => _actions.isEmpty ? null : _actions[_focus].run?.call(),
      onBack: () => Navigator.of(context).maybePop(),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        EnhancementsCatalogScreen.gamepadLayer,
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
      );
    });
    _reload();
  }

  @override
  void dispose() {
    GamepadNavigationManager.popLayer(EnhancementsCatalogScreen.gamepadLayer);
    _gamepadNav.dispose();
    _sourceSearch.dispose();
    _gameSearch.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _cycleTab(int delta) {
    final values = _HubTab.values;
    final next = values[(values.indexOf(_tab) + delta) % values.length];
    SfxService().playNavSound();
    setState(() {
      _tab = next;
      _focus = 0;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<void> _reload() async {
    try {
      final index = await _service.catalog.index();
      final games = await _service.games();
      final bytes = await _service.catalog.cacheBytes();
      final revisions = await (widget.loadRevisions ?? CatalogueUpdateService.instance.localRevisions)();
      if (!mounted) return;
      setState(() {
        _index = index;
        _games = games;
        _cacheBytes = bytes;
        _revisions = revisions;
      });
    } catch (error) {
      _log.w('Enhancements: catalogue tool failed to load: $error');
    }
  }

  void _move(int delta) {
    if (_actions.isEmpty) return;
    final next = (_focus + delta).clamp(0, _actions.length - 1);
    if (next == _focus) return;
    SfxService().playNavSound();
    setState(() => _focus = next);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _keys[_actions[next].key]?.currentContext;
      if (ctx != null) Scrollable.ensureVisible(ctx, alignment: 0.5);
    });
  }

  Future<void> _run(Future<String?> Function() body) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final message = await body();
      if (message != null && mounted) {
        AppNotification.showNotification(context, message, type: NotificationType.success);
      }
    } catch (error) {
      _log.w('Enhancements: catalogue action failed: $error');
      if (mounted) {
        AppNotification.showNotification(context, _t(EnhancementsLocale.failed), type: NotificationType.error);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      await _reload();
    }
  }

  Future<bool> _confirm(String body) => ConfirmActionDialog.show(
    context,
    title: _t(EnhancementsLocale.restore),
    body: body,
    confirmLabel: _t(EnhancementsLocale.confirm),
    cancelLabel: _t(EnhancementsLocale.cancel),
    icon: Symbols.settings_backup_restore_rounded,
  );

  void _syncAll() => _run(() async {
    await _service.catalog.refresh();
    await CatalogueUpdateService.instance.check(force: true, reread: true);
    return _t(EnhancementsLocale.syncAllDone);
  });

  void _checkUpdates() => _run(() async {
    final updated = await _service.catalog.refresh();
    // The bell's "new catalogues" notification follows the catalogue in use.
    await CatalogueUpdateService.instance.check(reread: true);
    return _t(updated ? EnhancementsLocale.updated : EnhancementsLocale.upToDate);
  });

  void _clearCache() => _run(() async {
    await _service.catalog.clearCache();
    await CatalogueUpdateService.instance.check(reread: true);
    return _t(EnhancementsLocale.cacheCleared);
  });

  Future<void> _restoreAll() async {
    if (!await _confirm(_t(EnhancementsLocale.restoreAllConfirm)) || !mounted) return;
    await _run(() async {
      await _service.restoreAll();
      return _t(EnhancementsLocale.restoreDone);
    });
  }

  Future<void> _restoreGame(EnhancementGameState game) async {
    if (!await _confirm(_t(EnhancementsLocale.restoreConfirm)) || !mounted) return;
    await _run(() async {
      await _service.restore(game.storeKey);
      return _t(EnhancementsLocale.restoreDone);
    });
  }

  Future<void> _openHdConsole(String folder) async {
    SfxService().playNavSound();
    final opened = await TextureCatalogService.openConsole(folder);
    if (!opened && mounted) {
      AppNotification.showNotification(context, _t(EnhancementsLocale.iosOnlyNote), type: NotificationType.info);
    }
  }

  Future<void> _openSkinConsole(String console) async {
    SfxService().playNavSound();
    try {
      final skins = await LibretroSkinService.create();
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => LibretroSkinCatalogScreen(console: console, skins: skins),
        ),
      );
    } catch (error) {
      _log.w('Skins catalogue failed to open for $console: $error');
      if (mounted) {
        AppNotification.showNotification(context, _t(EnhancementsLocale.failed), type: NotificationType.error);
      }
    }
  }

  static String _size(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  static String _engineName(String engine) => switch (engine) {
    'melonx' => 'RSwitch (Switch)',
    'rpcs3' => 'RPCS3 (PS3)',
    'armsx2' => 'ARMSX2 (PS2)',
    'dolphin' => 'Dolphin (GameCube / Wii)',
    'azahar' => 'Azahar (3DS)',
    'beetle' => 'Beetle PSX (PS1)',
    _ => engine,
  };

  String _catalogueLabel(UpdatableCatalogue catalogue) => switch (catalogue) {
    UpdatableCatalogue.enhancements => _t(EnhancementsLocale.title),
    UpdatableCatalogue.hdTextures => _t(EnhancementsLocale.catTextures),
    UpdatableCatalogue.unifiedCheats => _t(EnhancementsLocale.catUnifiedCheats),
    UpdatableCatalogue.communitySkins => _t(EnhancementsLocale.catCommunitySkins),
    UpdatableCatalogue.skinOverlays => _t(EnhancementsLocale.catSkinOverlays),
    UpdatableCatalogue.slangShaders => _t(EnhancementsLocale.catSlangShaders),
    UpdatableCatalogue.s2armPso => _t(EnhancementsLocale.catS2armPso),
  };

  IconData _catalogueIcon(UpdatableCatalogue catalogue) => switch (catalogue) {
    UpdatableCatalogue.enhancements => Symbols.auto_fix_high_rounded,
    UpdatableCatalogue.hdTextures => Symbols.hd_rounded,
    UpdatableCatalogue.unifiedCheats => Symbols.stars_rounded,
    UpdatableCatalogue.communitySkins => Symbols.stadia_controller_rounded,
    UpdatableCatalogue.skinOverlays => Symbols.touch_app_rounded,
    UpdatableCatalogue.slangShaders => Symbols.gradient_rounded,
    UpdatableCatalogue.s2armPso => Symbols.memory_rounded,
  };

  _HubTab? _tabForCatalogue(UpdatableCatalogue catalogue) => switch (catalogue) {
    UpdatableCatalogue.hdTextures => _HubTab.textures,
    UpdatableCatalogue.communitySkins || UpdatableCatalogue.skinOverlays => _HubTab.skins,
    UpdatableCatalogue.enhancements => _HubTab.sources,
    _ => null,
  };

  ({List<({String engine, String key, String title, String summary})> shown, int total}) _searchGames(String query) {
    final engines = _index?.json['engines'];
    if (engines is! Map || query.isEmpty) return (shown: const [], total: 0);
    final needle = query.toLowerCase();
    final matches = <({String engine, String key, String title, String summary})>[];
    var total = 0;
    for (final engineEntry in engines.entries) {
      final engineId = engineEntry.key.toString();
      final keys = (engineEntry.value is Map) ? (engineEntry.value as Map)['keys'] : null;
      if (keys is! Map) continue;
      for (final gameEntry in keys.entries) {
        final key = gameEntry.key.toString();
        final meta = gameEntry.value;
        if (meta is! List || meta.length < 2) continue;
        final title = meta[0]?.toString() ?? '';
        if (!title.toLowerCase().contains(needle) && !key.toLowerCase().contains(needle)) continue;
        total++;
        if (matches.length < 12) {
          final counts = meta[1] is Map ? Map<String, dynamic>.from(meta[1] as Map) : const <String, dynamic>{};
          final summary = counts.entries.map((e) => '${e.key} ${e.value}').join(' · ');
          matches.add((engine: engineId, key: key, title: title.isEmpty ? key : title, summary: summary));
        }
      }
    }
    return (shown: matches, total: total);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final glass = LiquidGlassTheme.of(context);
    final muted = theme.colorScheme.onSurface.withValues(alpha: 0.65);
    final actions = <_Action>[];
    final children = <Widget>[];

    void button(String key, String label, IconData icon, VoidCallback? onTap, {bool primary = false, bool destructive = false}) {
      actions.add(_Action(key, onTap));
      children
        ..add(
          KeyedSubtree(
            key: _keys.putIfAbsent(key, GlobalKey.new),
            child: GlassButton(
              key: ValueKey('enhancements-hub-$key'),
              label: label,
              icon: icon,
              expanded: true,
              focused: actions.length - 1 == _focus,
              variant: destructive
                  ? GlassButtonVariant.destructive
                  : primary
                      ? GlassButtonVariant.primary
                      : GlassButtonVariant.tonal,
              sound: GlassButtonSound.enter,
              onPressed: _busy ? null : onTap,
            ),
          ),
        )
        ..add(const GlassGap());
    }

    Widget line(String text, {double size = 9}) => Padding(
      padding: EdgeInsets.symmetric(horizontal: 6.r, vertical: 1.r),
      child: Text(text, style: theme.textTheme.bodyMedium?.copyWith(fontSize: size.r, color: muted)),
    );

    if (_tab == _HubTab.overview) {
      final index = _index;
      children.add(GlassSectionHeader(label: _t(EnhancementsLocale.toolTitle), first: true));
      if (_revisions.isNotEmpty) {
        children.add(
          Wrap(
            spacing: 8.r,
            runSpacing: 6.r,
            children: [
              for (final entry in _revisions.entries)
                Builder(
                  builder: (_) {
                    final targetTab = _tabForCatalogue(entry.key);
                    final card = GlassSurface(
                      role: GlassRole.bubble,
                      padding: EdgeInsets.symmetric(horizontal: 10.r, vertical: 6.r),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(_catalogueIcon(entry.key), size: 14.r, color: theme.colorScheme.primary),
                          SizedBox(width: 6.r),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(_catalogueLabel(entry.key), style: theme.textTheme.bodyMedium?.copyWith(fontSize: 9.r, fontWeight: FontWeight.w600)),
                              Text(
                                EnhancementsLocale.format(context, EnhancementsLocale.totalItems, {'count': entry.value.count}),
                                style: theme.textTheme.bodySmall?.copyWith(fontSize: 7.5.r, color: muted),
                              ),
                            ],
                          ),
                        ],
                      ),
                    );
                    if (targetTab == null) return card;
                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        SfxService().playNavSound();
                        setState(() {
                          _tab = targetTab;
                          _focus = 0;
                        });
                      },
                      child: card,
                    );
                  },
                ),
            ],
          ),
        );
        children.add(const GlassGap());
      }
      if (index != null) {
        children.add(
          GlassSurface(
            role: GlassRole.bubble,
            padding: EdgeInsets.symmetric(horizontal: 10.r, vertical: 2.r),
            child: TextField(
              key: const ValueKey('enhancements-hub-game-search'),
              controller: _gameSearch,
              decoration: InputDecoration(
                border: InputBorder.none,
                isDense: true,
                prefixIcon: Icon(Symbols.search_rounded, size: 16.r),
                suffixIcon: _gameQuery.isEmpty
                    ? null
                    : IconButton(
                        icon: Icon(Symbols.close_rounded, size: 16.r),
                        onPressed: () {
                          _gameSearch.clear();
                          setState(() => _gameQuery = '');
                        },
                      ),
                hintText: _t(EnhancementsLocale.searchGamesPlaceholder),
              ),
              onChanged: (value) => setState(() => _gameQuery = value.trim()),
            ),
          ),
        );
        children.add(const GlassGap());
        if (_gameQuery.isNotEmpty) {
          final found = _searchGames(_gameQuery);
          children.add(line(EnhancementsLocale.format(context, EnhancementsLocale.gamesFoundCount, {
            'shown': found.shown.length,
            'total': found.total,
          })));
          if (found.shown.isEmpty) {
            children
              ..add(GlassBanner(kind: GlassBannerKind.neutral, compact: true, message: _t(EnhancementsLocale.noFilteredResults)))
              ..add(const GlassGap());
          } else {
            for (final hit in found.shown) {
              children
                ..add(
                  GlassSurface(
                    role: GlassRole.bubble,
                    padding: EdgeInsets.symmetric(horizontal: 10.r, vertical: 6.r),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(hit.title, style: theme.textTheme.bodyMedium?.copyWith(fontSize: 9.5.r, fontWeight: FontWeight.w600)),
                        Text(
                          '${_engineName(hit.engine)} · ${hit.key}${hit.summary.isEmpty ? '' : ' · ${hit.summary}'}',
                          style: theme.textTheme.bodySmall?.copyWith(fontSize: 7.5.r, color: muted),
                        ),
                      ],
                    ),
                  ),
                )
                ..add(const GlassGap());
            }
          }
        }
        children.add(line('${_t(EnhancementsLocale.revision)}: ${index.revision}'));
        for (final engine in index.totals.entries) {
          final entries = Map<String, dynamic>.from((engine.value as Map)['entries'] as Map? ?? const {});
          final total = entries.values.fold<int>(0, (sum, value) => sum + (value as int));
          children.add(line('${_engineName(engine.key)}: $total · ${(engine.value as Map)['keys']} '
              '${entries.entries.map((e) => '${e.key} ${e.value}').join(' · ')}'));
        }
        children.add(line('${_t(EnhancementsLocale.cacheSize)}: ${_size(_cacheBytes)}'));
        children.add(const GlassGap());
      }
      if (_busy) {
        children
          ..add(const LinearProgressIndicator())
          ..add(const GlassGap());
      }
      button('syncAll', _t(EnhancementsLocale.syncAll), Symbols.sync_rounded, _syncAll, primary: true);
      button('update', _t(EnhancementsLocale.checkUpdates), Symbols.cloud_sync_rounded, _checkUpdates);
      button('cache', _t(EnhancementsLocale.clearCache), Symbols.delete_sweep_rounded, _clearCache);

      children.add(GlassSectionHeader(label: _t(EnhancementsLocale.gamesTitle)));
      if (_games.isEmpty) {
        children
          ..add(GlassBanner(kind: GlassBannerKind.neutral, compact: true, message: _t(EnhancementsLocale.noGames)))
          ..add(const GlassGap());
      }
      for (final game in _games) {
        final label = '${game.title.isEmpty ? game.key : game.title} · ${_engineName(game.engine)} · '
            '${EnhancementsLocale.format(context, EnhancementsLocale.activeCount, {'count': game.active.length})}';
        button('game:${game.storeKey}', label, Symbols.settings_backup_restore_rounded, () => _restoreGame(game));
      }
      if (_games.isNotEmpty) {
        button('restoreAll', _t(EnhancementsLocale.restoreAll), Symbols.restart_alt_rounded, _restoreAll,
            destructive: true);
      }
    } else if (_tab == _HubTab.textures) {
      children.add(GlassSectionHeader(label: _t(EnhancementsLocale.catTextures), first: true));
      final hdRev = _revisions[UpdatableCatalogue.hdTextures];
      if (hdRev != null) {
        children
          ..add(line(EnhancementsLocale.format(context, EnhancementsLocale.totalItems, {'count': hdRev.count})))
          ..add(const GlassGap());
      }
      if (!TextureCatalogService.supports('ps2')) {
        children
          ..add(GlassBanner(kind: GlassBannerKind.info, compact: true, message: _t(EnhancementsLocale.iosOnlyNote)))
          ..add(const GlassGap());
      }
      for (final console in _hdConsoles) {
        button('hd:${console.folder}', console.label, Symbols.hd_rounded, () => _openHdConsole(console.folder));
      }
    } else if (_tab == _HubTab.skins) {
      children.add(GlassSectionHeader(label: _t(EnhancementsLocale.hubSkins), first: true));
      final comm = _revisions[UpdatableCatalogue.communitySkins];
      final ov = _revisions[UpdatableCatalogue.skinOverlays];
      if (comm != null || ov != null) {
        final parts = <String>[
          if (comm != null) '${_t(EnhancementsLocale.catCommunitySkins)}: ${comm.count}',
          if (ov != null) '${_t(EnhancementsLocale.catSkinOverlays)}: ${ov.count}',
        ];
        children
          ..add(line(parts.join(' · ')))
          ..add(const GlassGap());
      }
      for (final console in _skinConsoles) {
        button('skin:${console.console}', console.label, Symbols.stadia_controller_rounded,
            () => _openSkinConsole(console.console));
      }
    } else {
      children.add(GlassSectionHeader(label: _t(EnhancementsLocale.sources), first: true));
      children.add(
        GlassSurface(
          role: GlassRole.bubble,
          padding: EdgeInsets.symmetric(horizontal: 10.r, vertical: 2.r),
          child: TextField(
            key: const ValueKey('enhancements-sources-search'),
            controller: _sourceSearch,
            decoration: InputDecoration(
              border: InputBorder.none,
              isDense: true,
              prefixIcon: Icon(Symbols.search_rounded, size: 16.r),
              suffixIcon: _sourceQuery.isEmpty
                  ? null
                  : IconButton(
                      icon: Icon(Symbols.close_rounded, size: 16.r),
                      onPressed: () {
                        _sourceSearch.clear();
                        setState(() => _sourceQuery = '');
                      },
                    ),
              hintText: _t(EnhancementsLocale.searchSourcesPlaceholder),
            ),
            onChanged: (value) => setState(() => _sourceQuery = value.trim().toLowerCase()),
          ),
        ),
      );
      children.add(const GlassGap());
      final allSources = _index?.sources ?? const <EnhancementSource>[];
      final filtered = _sourceQuery.isEmpty
          ? allSources
          : allSources
              .where((s) =>
                  s.name.toLowerCase().contains(_sourceQuery) ||
                  s.url.toLowerCase().contains(_sourceQuery) ||
                  s.license.toLowerCase().contains(_sourceQuery) ||
                  s.engines.any((e) => _engineName(e).toLowerCase().contains(_sourceQuery)))
              .toList();
      if (_sourceQuery.isNotEmpty) {
        children
          ..add(line(EnhancementsLocale.format(context, EnhancementsLocale.filteredCount, {
            'shown': filtered.length,
            'total': allSources.length,
          })))
          ..add(const GlassGap());
      }
      for (final EnhancementSource source in filtered) {
        children
          ..add(
            GlassSurface(
              role: GlassRole.bubble,
              padding: glass.bubblePadding,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(source.name, style: theme.textTheme.bodyLarge?.copyWith(fontSize: 10.5.r)),
                  Text(source.url, style: theme.textTheme.bodySmall?.copyWith(fontSize: 8.r, color: muted)),
                  Text('${source.engines.map(_engineName).join(', ')} · ${source.revision}',
                      style: theme.textTheme.bodySmall?.copyWith(fontSize: 8.r, color: muted)),
                  Text(source.license, style: theme.textTheme.bodySmall?.copyWith(fontSize: 8.r, color: muted)),
                ],
              ),
            ),
          )
          ..add(const GlassGap());
      }
      if (filtered.isEmpty && allSources.isNotEmpty) {
        children.add(GlassBanner(kind: GlassBannerKind.neutral, compact: true, message: _t(EnhancementsLocale.noFilteredResults)));
      }
    }

    _actions = actions;
    if (_focus >= actions.length) _focus = actions.isEmpty ? 0 : actions.length - 1;

    return GlassBackdrop(
      child: Material(
        color: Colors.transparent,
        child: SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(glass.margin, glass.gap, glass.margin, glass.gap),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                GlassSurface(
                  role: GlassRole.chrome,
                  padding: EdgeInsets.symmetric(horizontal: 10.r, vertical: 6.r),
                  child: Row(
                    children: [
                      GlassIconButton(
                        icon: Symbols.arrow_back_rounded,
                        tooltip: _t(EnhancementsLocale.back),
                        onPressed: () => Navigator.of(context).maybePop(),
                        sound: GlassButtonSound.back,
                        size: 26.r,
                      ),
                      SizedBox(width: 10.r),
                      Icon(Symbols.auto_fix_high_rounded, color: theme.colorScheme.primary, size: 16.r),
                      SizedBox(width: 8.r),
                      Expanded(
                        child: Text(
                          _t(EnhancementsLocale.toolTitle),
                          style: theme.textTheme.titleLarge?.copyWith(fontSize: 13.r),
                        ),
                      ),
                    ],
                  ),
                ),
                SizedBox(height: glass.gap),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: GlassSegmentedControl<_HubTab>(
                    key: const ValueKey('enhancements-hub-tabs'),
                    dense: true,
                    value: _tab,
                    segments: [
                      GlassSegment(value: _HubTab.overview, icon: Symbols.dashboard_rounded, label: _t(EnhancementsLocale.hubOverview)),
                      GlassSegment(value: _HubTab.textures, icon: Symbols.hd_rounded, label: _t(EnhancementsLocale.hubTextures)),
                      GlassSegment(value: _HubTab.skins, icon: Symbols.stadia_controller_rounded, label: _t(EnhancementsLocale.hubSkins)),
                      GlassSegment(
                        value: _HubTab.sources,
                        icon: Symbols.menu_book_rounded,
                        label: _index == null ? _t(EnhancementsLocale.hubSources) : '${_t(EnhancementsLocale.hubSources)} ${_index!.sources.length}',
                      ),
                    ],
                    onChanged: (tab) => setState(() {
                      _tab = tab;
                      _focus = 0;
                    }),
                  ),
                ),
                SizedBox(height: glass.gap),
                Expanded(
                  child: ListView(controller: _scroll, padding: EdgeInsets.only(bottom: glass.gap), children: children),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
