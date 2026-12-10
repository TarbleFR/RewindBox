import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/libretro_locale.dart';
import '../../models/game_model.dart';
import '../../models/system_model.dart';
import '../../services/libretro_core_catalog.dart';
import '../../services/libretro_internal_service.dart';
import '../../services/libretro_netplay_service.dart';
import '../../widgets/glass/glass_backdrop.dart';
import 'libretro_skin_manager_screen.dart';

/// Filter applied to the "Active rooms" tab.
enum _NetplayRoomFilter { console, all, owned, lan }

/// RetroArch-compatible Netplay hub opened from any Libretro playlist dropdown:
/// browse live public Lobby + LAN rooms, create/host a room on a local ROM,
/// join by RewindBox invite code (`RBN1:...`) or IP:port, and toggle visibility
/// of the in-game Multiplayer shortcut button.
class LibretroNetplayScreen extends StatefulWidget {
  const LibretroNetplayScreen({
    super.key,
    required this.system,
    this.games = const <GameModel>[],
    this.initialGame,
    this.fetchPublicRooms,
    this.discoverLanRooms,
    this.launchGame,
  });

  final SystemModel system;
  final List<GameModel> games;
  final GameModel? initialGame;

  /// Injectable hooks for deterministic widget tests.
  final Future<List<LibretroNetplayRoom>> Function()? fetchPublicRooms;
  final Future<List<LibretroNetplayRoom>> Function()? discoverLanRooms;
  final Future<LibretroLaunchOutcome> Function({
    required SystemModel system,
    required GameModel game,
    required Locale locale,
    required LibretroNetplayLaunchConfig netplay,
  })? launchGame;

  static const String iconAsset = 'assets/images/icons/netplay_multiplayer.png';

  @override
  State<LibretroNetplayScreen> createState() => _LibretroNetplayScreenState();
}

class _LibretroNetplayScreenState extends State<LibretroNetplayScreen>
    with SingleTickerProviderStateMixin, LibretroPageNavigation<LibretroNetplayScreen> {
  late final TabController _tabs;
  final TextEditingController _searchController = TextEditingController();
  final TextEditingController _nicknameController = TextEditingController(text: 'RewindBox');
  final TextEditingController _hostPasswordController = TextEditingController();
  final TextEditingController _customRelayController = TextEditingController();
  final TextEditingController _joinTargetController = TextEditingController();
  final TextEditingController _joinPasswordController = TextEditingController();

  LibretroNetplayPreferences _prefs = const LibretroNetplayPreferences();
  _NetplayRoomFilter _filter = _NetplayRoomFilter.console;
  bool _loadingRooms = true;
  bool _launching = false;
  String? _lobbyError;
  List<LibretroNetplayRoom> _publicRooms = const <LibretroNetplayRoom>[];
  List<LibretroNetplayRoom> _lanRooms = const <LibretroNetplayRoom>[];

  GameModel? _selectedHostGame;
  GameModel? _selectedJoinGame;
  bool _joinAsSpectator = false;

  String get _systemKey => LibretroInternalService.systemKey(widget.system);
  String _t(String key) => LibretroLocale.text(context, key);

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this);
    final playable = _playableGames;
    _selectedHostGame = widget.initialGame ?? (playable.isNotEmpty ? playable.first : null);
    _selectedJoinGame = _selectedHostGame;
    unawaited(_loadInitialData());
  }

  @override
  void dispose() {
    _tabs.dispose();
    _searchController.dispose();
    _nicknameController.dispose();
    _hostPasswordController.dispose();
    _customRelayController.dispose();
    _joinTargetController.dispose();
    _joinPasswordController.dispose();
    super.dispose();
  }

  List<GameModel> get _playableGames => widget.games
      .where((g) => (g.romPath ?? '').isNotEmpty)
      .toList(growable: false);

  Future<void> _loadInitialData() async {
    final loaded = await LibretroNetplayService.loadPreferences(
      syncNative: widget.fetchPublicRooms == null,
    );
    if (!mounted) return;
    setState(() {
      _prefs = loaded;
      _nicknameController.text = loaded.nickname;
      _customRelayController.text = loaded.customRelayAddress;
    });
    await _refreshRooms();
  }

  Future<void> _refreshRooms() async {
    if (mounted) {
      setState(() {
        _loadingRooms = true;
        _lobbyError = null;
      });
    }
    List<LibretroNetplayRoom> pub = const <LibretroNetplayRoom>[];
    List<LibretroNetplayRoom> lan = const <LibretroNetplayRoom>[];
    String? err;

    final pubFuture = (widget.fetchPublicRooms ?? LibretroNetplayService.fetchPublicRooms)()
        .then((rooms) => pub = rooms)
        .catchError((Object e) {
      err = e.toString();
      return const <LibretroNetplayRoom>[];
    });
    final lanFuture = (widget.discoverLanRooms ?? LibretroNetplayService.discoverLanRooms)()
        .then((rooms) => lan = rooms)
        .catchError((Object _) => const <LibretroNetplayRoom>[]);

    await Future.wait<void>(<Future<void>>[pubFuture, lanFuture]);
    if (!mounted) return;
    setState(() {
      _publicRooms = pub;
      _lanRooms = lan;
      _lobbyError = err;
      _loadingRooms = false;
    });
  }

  Future<void> _updatePrefs(LibretroNetplayPreferences updated) async {
    setState(() => _prefs = updated);
    await LibretroNetplayService.savePreferences(
      updated,
      syncNative: widget.fetchPublicRooms == null,
    );
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  List<LibretroNetplayRoom> _filteredRooms() {
    final query = _searchController.text.trim().toLowerCase();
    final combined = <LibretroNetplayRoom>[..._lanRooms, ..._publicRooms];
    final playable = _playableGames;

    final filtered = combined.where((room) {
      if (query.isNotEmpty) {
        final hay = '${room.gameName} ${room.username} ${room.coreName}'.toLowerCase();
        if (!hay.contains(query)) return false;
      }
      switch (_filter) {
        case _NetplayRoomFilter.console:
          return room.isLan || LibretroNetplayService.roomMatchesSystem(room, _systemKey);
        case _NetplayRoomFilter.all:
          return true;
        case _NetplayRoomFilter.owned:
          return LibretroNetplayService.matchGameForRoom(room, playable) != null;
        case _NetplayRoomFilter.lan:
          return room.isLan;
      }
    }).toList();

    filtered.sort((a, b) {
      if (a.isLan != b.isLan) return a.isLan ? -1 : 1;
      final aMatch = LibretroNetplayService.matchGameForRoom(a, playable) != null;
      final bMatch = LibretroNetplayService.matchGameForRoom(b, playable) != null;
      if (aMatch != bMatch) return aMatch ? -1 : 1;
      final aSys = LibretroNetplayService.roomMatchesSystem(a, _systemKey);
      final bSys = LibretroNetplayService.roomMatchesSystem(b, _systemKey);
      if (aSys != bSys) return aSys ? -1 : 1;
      return a.gameName.toLowerCase().compareTo(b.gameName.toLowerCase());
    });
    return filtered;
  }

  Future<GameModel?> _pickLocalGame({String? titleHint}) async {
    final playable = _playableGames;
    if (playable.isEmpty) {
      _showSnack(_t('netplayNoGamesAvailable'));
      return null;
    }
    return showModalBottomSheet<GameModel>(
      context: context,
      backgroundColor: const Color(0xFF141821),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Text(
                titleHint ?? _t('netplaySelectGame'),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: playable.length,
                itemBuilder: (context, index) {
                  final game = playable[index];
                  return ListTile(
                    title: Text(
                      game.name,
                      style: const TextStyle(color: Colors.white),
                    ),
                    subtitle: Text(
                      game.romname,
                      style: const TextStyle(color: Colors.white60, fontSize: 12),
                    ),
                    onTap: () => Navigator.of(sheetContext).pop(game),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<String?> _promptPassword() async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: const Color(0xFF171C26),
        title: Text(
          _t('netplayPassword'),
          style: const TextStyle(color: Colors.white),
        ),
        content: TextField(
          controller: controller,
          obscureText: true,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            hintText: _t('netplayPassword'),
            hintStyle: const TextStyle(color: Colors.white54),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(_t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: Text(_t('netplayJoinAsPlayer')),
          ),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  Future<void> _performLaunch({
    required GameModel game,
    required LibretroNetplayLaunchConfig config,
  }) async {
    if (_launching) return;
    setState(() => _launching = true);
    try {
      final locale = Localizations.localeOf(context);
      final launcher = widget.launchGame ??
          ({
            required SystemModel system,
            required GameModel game,
            required Locale locale,
            required LibretroNetplayLaunchConfig netplay,
          }) =>
              LibretroInternalService.launch(
                system: system,
                game: game,
                locale: locale,
                netplay: netplay,
              );
      final outcome = await launcher(
        system: widget.system,
        game: game,
        locale: locale,
        netplay: config,
      );
      if (!mounted) return;
      if (!outcome.success) {
        final message = LibretroLocale.launchError(
          locale,
          outcome.errorCode,
          outcome.messageFiles,
        );
        _showSnack(message);
      }
    } finally {
      if (mounted) setState(() => _launching = false);
    }
  }

  Future<void> _joinRoom(LibretroNetplayRoom room, {required bool spectate}) async {
    final playable = _playableGames;
    var game = LibretroNetplayService.matchGameForRoom(room, playable);
    if (game == null) {
      game = await _pickLocalGame(titleHint: _t('netplayPickGameToJoin'));
      if (game == null || !mounted) return;
    }
    var password = '';
    final needsPassword = spectate ? room.hasSpectatePassword : room.hasPassword;
    if (needsPassword) {
      final entered = await _promptPassword();
      if (entered == null || !mounted) return;
      password = entered;
    }
    final nick = _nicknameController.text.trim().isEmpty
        ? _prefs.nickname
        : _nicknameController.text.trim();
    final matchedCore = room.matchedCoreId;
    final systemCores = LibretroCoreCatalog.coresFor(_systemKey).map((c) => c.id);
    final coreOverride =
        matchedCore != null && systemCores.contains(matchedCore) ? matchedCore : null;
    final config = LibretroNetplayLaunchConfig(
      role: spectate ? LibretroNetplayRole.spectator : LibretroNetplayRole.client,
      nickname: nick,
      hostAddress: room.effectiveHost,
      port: room.effectivePort,
      useRelay: room.usesRelay,
      mitmSession: room.usesRelay ? room.mitmSession : '',
      password: spectate ? '' : password,
      spectatePassword: spectate ? password : '',
      inputLatencyFrames: _prefs.inputLatencyFrames,
      coreIdOverride: coreOverride,
    );
    await _performLaunch(game: game, config: config);
  }

  Future<void> _startHostRoom() async {
    final game = _selectedHostGame;
    if (game == null) {
      _showSnack(_t('netplayNoGamesAvailable'));
      return;
    }
    final updated = _prefs.copyWith(
      nickname: _nicknameController.text.trim().isEmpty
          ? 'RewindBox'
          : _nicknameController.text.trim(),
      customRelayAddress: _customRelayController.text.trim(),
    );
    await _updatePrefs(updated);
    final config = LibretroNetplayLaunchConfig(
      role: LibretroNetplayRole.host,
      nickname: updated.nickname,
      useRelay: updated.useRelay,
      relayServer: updated.relayServer,
      customRelayAddress: updated.customRelayAddress,
      password: _hostPasswordController.text,
      publicRoom: updated.publicRoom,
      maxPlayers: updated.maxPlayers,
      inputLatencyFrames: updated.inputLatencyFrames,
    );
    await _performLaunch(game: game, config: config);
  }

  Future<void> _joinByCodeOrIp() async {
    final parsed = LibretroNetplayService.parseJoinTarget(_joinTargetController.text);
    if (parsed == null) {
      _showSnack(_t('netplayErrorInvalidTarget'));
      return;
    }
    var game = _selectedJoinGame;
    if (parsed.gameName.isNotEmpty) {
      game = LibretroNetplayService.matchGameByTitle(parsed.gameName, _playableGames) ?? game;
    }
    if (game == null) {
      game = await _pickLocalGame(titleHint: _t('netplayPickGameToJoin'));
      if (game == null || !mounted) return;
    }
    final nick = _nicknameController.text.trim().isEmpty
        ? _prefs.nickname
        : _nicknameController.text.trim();
    final systemCores = LibretroCoreCatalog.coresFor(_systemKey).map((c) => c.id);
    final coreOverride = parsed.coreId.isNotEmpty && systemCores.contains(parsed.coreId)
        ? parsed.coreId
        : null;
    final config = LibretroNetplayLaunchConfig(
      role: _joinAsSpectator ? LibretroNetplayRole.spectator : LibretroNetplayRole.client,
      nickname: nick,
      hostAddress: parsed.host,
      port: parsed.port,
      useRelay: parsed.mitmSession.length == 16,
      mitmSession: parsed.mitmSession,
      password: _joinAsSpectator ? '' : _joinPasswordController.text,
      spectatePassword: _joinAsSpectator ? _joinPasswordController.text : '',
      inputLatencyFrames: _prefs.inputLatencyFrames,
      coreIdOverride: coreOverride,
    );
    await _performLaunch(game: game, config: config);
  }

  @override
  Widget build(BuildContext context) {
    return libretroPage(
      Scaffold(
        backgroundColor: Colors.black,
        body: GlassBackdrop(
          child: SafeArea(
            child: Column(
              children: [
                _buildHeader(),
                _buildHudToggleStrip(),
                TabBar(
                  controller: _tabs,
                  indicatorColor: const Color(0xFF4ADE80),
                  labelColor: Colors.white,
                  unselectedLabelColor: Colors.white60,
                  tabs: [
                    Tab(key: const ValueKey('netplay-tab-rooms'), text: _t('netplayTabRooms')),
                    Tab(key: const ValueKey('netplay-tab-host'), text: _t('netplayTabHost')),
                    Tab(key: const ValueKey('netplay-tab-join'), text: _t('netplayTabJoin')),
                  ],
                ),
                Expanded(
                  child: TabBarView(
                    controller: _tabs,
                    children: [
                      _buildRoomsTab(),
                      _buildHostTab(),
                      _buildJoinTab(),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 12, 4),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back_ios_new_rounded, color: Colors.white),
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          Image.asset(
            LibretroNetplayScreen.iconAsset,
            width: 32,
            height: 16,
            color: const Color(0xFF4ADE80),
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => const Icon(
              Icons.sports_esports_rounded,
              color: Color(0xFF4ADE80),
              size: 22,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _t('netplay'),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Text(
                  widget.system.realName,
                  style: const TextStyle(color: Colors.white60, fontSize: 12),
                ),
              ],
            ),
          ),
          IconButton(
            key: const ValueKey('netplay-refresh-button'),
            tooltip: _t('netplayRefresh'),
            onPressed: _loadingRooms ? null : _refreshRooms,
            icon: _loadingRooms
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white70),
                  )
                : const Icon(Icons.refresh_rounded, color: Colors.white),
          ),
        ],
      ),
    );
  }

  Widget _buildHudToggleStrip() {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              _t('netplayHideInGameButton'),
              style: const TextStyle(color: Colors.white70, fontSize: 13),
            ),
          ),
          Switch.adaptive(
            key: const ValueKey('netplay-hide-hud-switch'),
            value: _prefs.hideInGameButton,
            onChanged: (hidden) => unawaited(
              _updatePrefs(_prefs.copyWith(hideInGameButton: hidden)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRoomsTab() {
    final rooms = _filteredRooms();
    final playable = _playableGames;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
          child: TextField(
            controller: _searchController,
            onChanged: (_) => setState(() {}),
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search_rounded, color: Colors.white54),
              hintText: _t('netplaySearchPlaceholder'),
              hintStyle: const TextStyle(color: Colors.white38),
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.07),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              isDense: true,
            ),
          ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Row(
            children: [
              _filterChip(_NetplayRoomFilter.console, _t('netplayFilterConsole')),
              const SizedBox(width: 8),
              _filterChip(_NetplayRoomFilter.all, _t('netplayFilterAll')),
              const SizedBox(width: 8),
              _filterChip(_NetplayRoomFilter.owned, _t('netplayFilterOwned')),
              const SizedBox(width: 8),
              _filterChip(_NetplayRoomFilter.lan, _t('netplayFilterLan')),
            ],
          ),
        ),
        Expanded(
          child: _loadingRooms
              ? const Center(child: CircularProgressIndicator(color: Color(0xFF4ADE80)))
              : rooms.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _lobbyError != null
                                  ? _t('netplayLobbyError')
                                  : _t('netplayNoRooms'),
                              textAlign: TextAlign.center,
                              style: const TextStyle(color: Colors.white70, fontSize: 15),
                            ),
                            const SizedBox(height: 12),
                            OutlinedButton.icon(
                              onPressed: _refreshRooms,
                              icon: const Icon(Icons.refresh_rounded),
                              label: Text(_t('netplayRefresh')),
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 20),
                      itemCount: rooms.length,
                      itemBuilder: (context, index) {
                        final room = rooms[index];
                        final matchedGame =
                            LibretroNetplayService.matchGameForRoom(room, playable);
                        return _buildRoomCard(room, matchedGame);
                      },
                    ),
        ),
      ],
    );
  }

  Widget _filterChip(_NetplayRoomFilter value, String label) {
    final selected = _filter == value;
    return ChoiceChip(
      label: Text(label),
      selected: selected,
      onSelected: (_) => setState(() => _filter = value),
      selectedColor: const Color(0xFF4ADE80).withValues(alpha: 0.25),
      backgroundColor: Colors.white.withValues(alpha: 0.08),
      labelStyle: TextStyle(
        color: selected ? const Color(0xFF4ADE80) : Colors.white70,
        fontSize: 12,
      ),
    );
  }

  Widget _buildRoomCard(LibretroNetplayRoom room, GameModel? matchedGame) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: matchedGame != null
              ? const Color(0xFF4ADE80).withValues(alpha: 0.45)
              : Colors.white.withValues(alpha: 0.1),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  room.gameName.isNotEmpty ? room.gameName : room.coreName,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (room.hasPassword)
                const Padding(
                  padding: EdgeInsets.only(left: 6),
                  child: Icon(Icons.lock_rounded, color: Colors.amber, size: 16),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              if (room.username.isNotEmpty) _badge(room.username, Colors.white24),
              if (room.coreName.isNotEmpty) _badge(room.coreName, Colors.blueGrey.shade700),
              if (room.isLan)
                _badge('LAN', Colors.teal.shade700)
              else if (room.usesRelay)
                _badge(_t('netplayModeRelay'), Colors.indigo.shade700)
              else
                _badge(_t('netplayModeDirect'), Colors.grey.shade800),
              if (matchedGame != null)
                _badge(_t('netplayGameMatched'), const Color(0xFF166534)),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: _launching ? null : () => _joinRoom(room, spectate: false),
                  child: Text(_t('netplayJoinAsPlayer')),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: _launching ? null : () => _joinRoom(room, spectate: true),
                child: Text(_t('netplayJoinAsSpectator')),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _badge(String text, Color bg) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        text,
        style: const TextStyle(color: Colors.white, fontSize: 11),
      ),
    );
  }

  Widget _buildHostTab() {
    final playable = _playableGames;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
        _sectionCard(
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              _t('netplaySelectGame'),
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
            subtitle: Text(
              _selectedHostGame?.name ?? _t('netplayNoGamesAvailable'),
              style: const TextStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
            trailing: const Icon(Icons.chevron_right_rounded, color: Colors.white54),
            onTap: playable.isEmpty
                ? null
                : () async {
                    final picked = await _pickLocalGame();
                    if (picked != null && mounted) {
                      setState(() => _selectedHostGame = picked);
                    }
                  },
          ),
        ),
        const SizedBox(height: 12),
        _sectionCard(
          child: Column(
            children: [
              TextField(
                controller: _nicknameController,
                style: const TextStyle(color: Colors.white),
                decoration: InputDecoration(
                  labelText: _t('netplayNickname'),
                  labelStyle: const TextStyle(color: Colors.white60),
                ),
              ),
              const SizedBox(height: 8),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _t('netplayPublicRoom'),
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
                value: _prefs.publicRoom,
                onChanged: (v) => unawaited(_updatePrefs(_prefs.copyWith(publicRoom: v))),
              ),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _t('netplayUseRelay'),
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
                value: _prefs.useRelay,
                onChanged: (v) => unawaited(_updatePrefs(_prefs.copyWith(useRelay: v))),
              ),
              if (_prefs.useRelay) ...[
                DropdownButtonFormField<LibretroNetplayRelayServer>(
                  key: ValueKey<LibretroNetplayRelayServer>(_prefs.relayServer),
                  initialValue: _prefs.relayServer,
                  dropdownColor: const Color(0xFF171C26),
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    labelText: _t('netplayRelayRegion'),
                    labelStyle: const TextStyle(color: Colors.white60),
                  ),
                  items: LibretroNetplayRelayServer.values
                      .map(
                        (s) => DropdownMenuItem<LibretroNetplayRelayServer>(
                          value: s,
                          child: Text(_t(s.labelKey)),
                        ),
                      )
                      .toList(),
                  onChanged: (value) {
                    if (value != null) {
                      unawaited(_updatePrefs(_prefs.copyWith(relayServer: value)));
                    }
                  },
                ),
                if (_prefs.relayServer == LibretroNetplayRelayServer.custom) ...[
                  const SizedBox(height: 8),
                  TextField(
                    controller: _customRelayController,
                    style: const TextStyle(color: Colors.white),
                    decoration: InputDecoration(
                      labelText: _t('netplayRelayCustom'),
                      hintText: _t('netplayAddressPlaceholder'),
                      labelStyle: const TextStyle(color: Colors.white60),
                      hintStyle: const TextStyle(color: Colors.white38),
                    ),
                  ),
                ],
              ],
              const SizedBox(height: 8),
              TextField(
                controller: _hostPasswordController,
                obscureText: true,
                style: const TextStyle(color: Colors.white),
                decoration: InputDecoration(
                  labelText: _t('netplayPassword'),
                  labelStyle: const TextStyle(color: Colors.white60),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<int>(
                      key: ValueKey<int>(_prefs.maxPlayers),
                      initialValue: _prefs.maxPlayers,
                      dropdownColor: const Color(0xFF171C26),
                      style: const TextStyle(color: Colors.white),
                      decoration: InputDecoration(
                        labelText: _t('netplayMaxPlayers'),
                        labelStyle: const TextStyle(color: Colors.white60),
                      ),
                      items: const <int>[2, 3, 4]
                          .map((n) => DropdownMenuItem<int>(value: n, child: Text(n.toString())))
                          .toList(),
                      onChanged: (value) {
                        if (value != null) {
                          unawaited(_updatePrefs(_prefs.copyWith(maxPlayers: value)));
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: DropdownButtonFormField<int>(
                      key: ValueKey<int>(_prefs.inputLatencyFrames),
                      initialValue: _prefs.inputLatencyFrames,
                      dropdownColor: const Color(0xFF171C26),
                      style: const TextStyle(color: Colors.white),
                      decoration: InputDecoration(
                        labelText: _t('netplayInputLatency'),
                        labelStyle: const TextStyle(color: Colors.white60),
                      ),
                      items: const <int>[0, 1, 2, 3, 4]
                          .map((n) => DropdownMenuItem<int>(value: n, child: Text(n.toString())))
                          .toList(),
                      onChanged: (value) {
                        if (value != null) {
                          unawaited(_updatePrefs(_prefs.copyWith(inputLatencyFrames: value)));
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const ValueKey('netplay-launch-host-button'),
          onPressed: (_launching || _selectedHostGame == null) ? null : _startHostRoom,
          icon: const Icon(Icons.play_arrow_rounded),
          label: Text(_t('netplayLaunchAndHost')),
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(48),
          ),
        ),
        ],
      ),
    );
  }

  Widget _buildJoinTab() {
    final playable = _playableGames;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
        _sectionCard(
          child: Column(
            children: [
              TextField(
                key: const ValueKey('netplay-join-target-field'),
                controller: _joinTargetController,
                style: const TextStyle(color: Colors.white),
                decoration: InputDecoration(
                  labelText: _t('netplayJoinCodeOrIp'),
                  hintText: _t('netplayAddressPlaceholder'),
                  labelStyle: const TextStyle(color: Colors.white60),
                  hintStyle: const TextStyle(color: Colors.white38),
                  suffixIcon: IconButton(
                    icon: const Icon(Icons.content_paste_rounded, color: Colors.white70),
                    onPressed: () async {
                      final data = await Clipboard.getData(Clipboard.kTextPlain);
                      final text = data?.text?.trim() ?? '';
                      if (text.isNotEmpty && mounted) {
                        setState(() => _joinTargetController.text = text);
                      }
                    },
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _joinPasswordController,
                obscureText: true,
                style: const TextStyle(color: Colors.white),
                decoration: InputDecoration(
                  labelText: _t('netplayPassword'),
                  labelStyle: const TextStyle(color: Colors.white60),
                ),
              ),
              const SizedBox(height: 10),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _t('netplayJoinAsSpectator'),
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
                value: _joinAsSpectator,
                onChanged: (v) => setState(() => _joinAsSpectator = v),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _t('netplaySelectGame'),
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                subtitle: Text(
                  _selectedJoinGame?.name ?? _t('netplayNoGamesAvailable'),
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
                trailing: const Icon(Icons.chevron_right_rounded, color: Colors.white54),
                onTap: playable.isEmpty
                    ? null
                    : () async {
                        final picked = await _pickLocalGame();
                        if (picked != null && mounted) {
                          setState(() => _selectedJoinGame = picked);
                        }
                      },
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const ValueKey('netplay-launch-join-button'),
          onPressed: _launching ? null : _joinByCodeOrIp,
          icon: const Icon(Icons.login_rounded),
          label: Text(_t('netplayLaunchAndJoin')),
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(48),
          ),
        ),
        ],
      ),
    );
  }

  Widget _sectionCard({required Widget child}) {
    return Material(
      color: Colors.white.withValues(alpha: 0.07),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: Colors.white.withValues(alpha: 0.1)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: child,
      ),
    );
  }
}
