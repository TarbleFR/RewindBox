import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/console_manager_locale.dart';
import '../l10n/dolphin_netplay_locale.dart';
import '../services/dolphin_internal_v2_service.dart';
import '../services/dolphin_netplay_service.dart';
import '../services/embedded_engine_policy.dart';
import '../services/home_music_service.dart';
import 'dolphin_netplay_icon.dart';

/// Full Dolphin Netplay sheet opened from the Wii/GameCube playlist dropdown menu.
class DolphinNetPlaySheet extends StatefulWidget {
  final String systemFolder;

  const DolphinNetPlaySheet({
    super.key,
    required this.systemFolder,
  });

  static Future<void> open(
    BuildContext context, {
    required String systemFolder,
  }) =>
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: Theme.of(context).colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (_) => FractionallySizedBox(
          heightFactor: 0.92,
          child: DolphinNetPlaySheet(systemFolder: systemFolder),
        ),
      );

  @override
  State<DolphinNetPlaySheet> createState() => _DolphinNetPlaySheetState();
}

class _DolphinNetPlaySheetState extends State<DolphinNetPlaySheet>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  Timer? _pollTimer;
  bool _pollInFlight = false;
  bool _loadingInit = true;
  bool _loadingSessions = false;
  bool _busy = false;
  bool _launchingGame = false;

  bool _available = false;
  String _localVersion = '';
  List<DolphinNetPlayRegion> _regions = DolphinNetPlayRegion.defaults;
  List<DolphinNetPlayLocalGame> _localGames = const [];
  List<DolphinNetPlaySessionEntry> _publicSessions = const [];
  String _browseError = '';
  DolphinNetPlayState _room = const DolphinNetPlayState();
  bool _hudButtonHidden = false;

  // Browse filters
  final _searchCtrl = TextEditingController();
  String _filterRegion = '';
  bool _hideInGame = false;
  bool _hideIncompatible = false;

  // Join & Host controllers
  final _nickCtrl = TextEditingController(text: 'Player');
  final _joinAddrCtrl = TextEditingController();
  final _joinPortCtrl = TextEditingController(text: '2626');
  final _hostPortCtrl = TextEditingController(text: '2626');
  final _roomNameCtrl = TextEditingController();
  final _roomPassCtrl = TextEditingController();
  final _chatCtrl = TextEditingController();

  bool _joinUseTraversal = true;
  String _hostGamePath = '';
  bool _hostUseTraversal = true;
  bool _hostUseIndex = false;
  String _hostRegion = 'EU';
  int _hostBuffer = 5;
  String _hostNetworkMode = 'fixeddelay';
  bool _hostSyncSaves = true;
  bool _hostWriteSaves = false;
  bool _hostSyncCodes = true;
  bool _hostStrictSync = false;

  String _t(String key) => DolphinNetPlayLocale.text(context, key);

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this);
    _init();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _tabs.dispose();
    _searchCtrl.dispose();
    _nickCtrl.dispose();
    _joinAddrCtrl.dispose();
    _joinPortCtrl.dispose();
    _hostPortCtrl.dispose();
    _roomNameCtrl.dispose();
    _roomPassCtrl.dispose();
    _chatCtrl.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    final ready = await DolphinNetPlayService.ensureReady();
    if (!mounted) return;
    final sys = widget.systemFolder.toLowerCase();
    final preferredGames = ready.games.where((g) => g.system == sys).toList();
    final defaultGame = preferredGames.isNotEmpty
        ? preferredGames.first
        : (ready.games.isNotEmpty ? ready.games.first : null);
    setState(() {
      _loadingInit = false;
      _available = ready.available;
      _localVersion = ready.version;
      _regions = ready.regions;
      _localGames = ready.games;
      _room = ready.state;
      _hudButtonHidden = ready.preferences.buttonHidden;
      _nickCtrl.text = ready.preferences.nickname;
      _joinUseTraversal = ready.preferences.useTraversal;
      _joinAddrCtrl.text = ready.preferences.lastAddress;
      _joinPortCtrl.text = '${ready.preferences.connectPort}';
      _hostUseTraversal = ready.preferences.useTraversal;
      _hostPortCtrl.text = '${ready.preferences.hostPort}';
      _hostUseIndex = ready.preferences.useIndex;
      _roomNameCtrl.text = ready.preferences.indexName;
      _hostRegion = ready.preferences.region;
      _hostBuffer = ready.preferences.buffer;
      _hostNetworkMode = ready.preferences.networkMode;
      _hostSyncSaves = ready.preferences.syncSaves;
      _hostWriteSaves = ready.preferences.writeSaves;
      _hostSyncCodes = ready.preferences.syncCodes;
      _hostStrictSync = ready.preferences.strictSettingsSync;
      _hostGamePath = defaultGame?.path ?? '';
    });
    if (_available) {
      _startPolling();
      unawaited(_refreshPublicSessions());
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 600),
      (_) => _pollState(),
    );
  }

  Future<void> _pollState() async {
    if (!_available || _pollInFlight || !mounted) return;
    _pollInFlight = true;
    try {
      final st = await DolphinNetPlayService.readState();
      if (!mounted) return;
      setState(() => _room = st);
      if (st.bootPending && !_launchingGame && st.bootPendingPath.isNotEmpty) {
        unawaited(_launchPendingNetPlayGame(st));
      }
    } finally {
      _pollInFlight = false;
    }
  }

  Future<void> _launchPendingNetPlayGame(DolphinNetPlayState st) async {
    if (_launchingGame) return;
    _launchingGame = true;
    try {
      final sys = st.bootPendingSystem.isNotEmpty
          ? st.bootPendingSystem
          : widget.systemFolder.toLowerCase();
      final policy = EmbeddedEnginePolicy.instance;
      await policy.load();
      if (!mounted) return;
      if (!policy.allows(sys)) {
        _snack(
          ConsoleManagerLocale.format(
            Localizations.localeOf(context),
            ConsoleManagerLocale.launchEngineOff,
            {'console': sys == 'gc' ? 'Nintendo GameCube' : 'Nintendo Wii'},
          ),
        );
        await DolphinNetPlayService.sendCommand({'kind': 'stopGame'});
        return;
      }
      final report = await HomeMusicService().holdForSideSession(
        launch: () => DolphinInternalV2Service.launchNetPlay(
          folderName: sys,
          gamePath: st.bootPendingPath,
          gameTitle: st.selectedGameName,
        ),
        started: (r) => r.ready,
        ended: () => HomeMusicService.embeddedSessionEnded('ios_dolphin_internal'),
      );
      if (!mounted) return;
      if (!report.ready) {
        _snack(report.message.isNotEmpty ? report.message : _t('joinFailed'));
        await DolphinNetPlayService.sendCommand({'kind': 'stopGame'});
      }
    } finally {
      _launchingGame = false;
    }
  }

  Future<void> _refreshPublicSessions() async {
    if (!_available || _loadingSessions) return;
    setState(() {
      _loadingSessions = true;
      _browseError = '';
    });
    final res = await DolphinNetPlayService.fetchPublicSessions(
      region: _filterRegion,
    );
    if (!mounted) return;
    setState(() {
      _loadingSessions = false;
      if (res.localVersion.isNotEmpty) _localVersion = res.localVersion;
      if (res.ok) {
        _publicSessions = res.sessions;
        _browseError = '';
      } else {
        _publicSessions = const [];
        _browseError = res.error;
      }
    });
  }

  void _snack(String message) {
    if (!mounted || message.isEmpty) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 4)),
    );
  }

  Future<void> _toggleHudButton() async {
    final next = !_hudButtonHidden;
    final stored = await DolphinNetPlayService.setButtonHidden(next);
    if (mounted) setState(() => _hudButtonHidden = stored);
  }

  Future<void> _joinPublicSession(DolphinNetPlaySessionEntry session) async {
    if (_busy) return;
    var targetId = session.serverId;
    if (session.hasPassword) {
      final pw = await _promptPassword();
      if (pw == null || !mounted) return;
      final decrypted = await DolphinNetPlayService.decryptSessionId(
        serverId: session.serverId,
        password: pw,
      );
      if (!mounted) return;
      if (decrypted == null) {
        _snack(_t('wrongPasswordHelp'));
        return;
      }
      targetId = decrypted;
    }
    await _performJoin(
      useTraversal: session.isTraversal,
      address: targetId,
      port: session.port,
    );
  }

  Future<String?> _promptPassword() async {
    final ctrl = TextEditingController();
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t('enterPassword')),
        content: TextField(
          controller: ctrl,
          obscureText: true,
          autofocus: true,
          decoration: InputDecoration(hintText: _t('enterPassword')),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(_t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: Text(_t('apply')),
          ),
        ],
      ),
    );
    ctrl.dispose();
    return res;
  }

  Future<void> _performJoin({
    required bool useTraversal,
    required String address,
    required int port,
  }) async {
    final validation = DolphinNetPlayService.validateJoin(
      useTraversal: useTraversal,
      address: address,
      port: port,
    );
    if (validation != null) {
      _snack(_t('missingAddress'));
      return;
    }
    setState(() => _busy = true);
    final (ok, error) = await DolphinNetPlayService.joinRoom(
      useTraversal: useTraversal,
      address: address,
      port: port,
      nickname: _nickCtrl.text,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok) {
      _snack('${_t('joinFailed')}${error.isNotEmpty ? ': $error' : ''}');
    }
    await _pollState();
  }

  Future<void> _performHost() async {
    if (_busy) return;
    if (_hostGamePath.isEmpty) {
      _snack(_t('selectGame'));
      return;
    }
    final port = int.tryParse(_hostPortCtrl.text.trim()) ?? 2626;
    final selectedGame = _localGames.where((g) => g.path == _hostGamePath).firstOrNull;
    final fallbackName = selectedGame?.name ?? 'RewindBox';
    setState(() => _busy = true);
    final (ok, error) = await DolphinNetPlayService.hostRoom(
      gamePath: _hostGamePath,
      nickname: _nickCtrl.text,
      useTraversal: _hostUseTraversal,
      port: port.clamp(1, 65535),
      useIndex: _hostUseIndex,
      indexName: _roomNameCtrl.text.trim().isEmpty
          ? fallbackName
          : _roomNameCtrl.text.trim(),
      indexRegion: _hostRegion,
      indexPassword: _roomPassCtrl.text,
      buffer: _hostBuffer,
      networkMode: _hostNetworkMode,
      syncSaves: _hostSyncSaves,
      writeSaves: _hostWriteSaves,
      syncCodes: _hostSyncCodes,
      strictSettingsSync: _hostStrictSync,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok) {
      _snack('${_t('hostFailed')}${error.isNotEmpty ? ': $error' : ''}');
    }
    await _pollState();
  }

  Future<void> _openPadMappingDialog() async {
    final isWii = _room.selectedGameSystem == 'wii' ||
        widget.systemFolder.toLowerCase() == 'wii';
    final current = List<int>.from(isWii ? _room.wiimoteMapping : _room.padMapping);
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(_t('padMapping')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var port = 0; port < 4; port++)
                Row(
                  children: [
                    Expanded(child: Text('${isWii ? 'Wii' : 'GC'} ${port + 1}')),
                    DropdownButton<int>(
                      value: _room.players.any((p) => p.pid == current[port])
                          ? current[port]
                          : 0,
                      items: [
                        DropdownMenuItem(value: 0, child: Text(_t('none'))),
                        for (final p in _room.players)
                          DropdownMenuItem(
                            value: p.pid,
                            child: Text('${p.pid}. ${p.name}'),
                          ),
                      ],
                      onChanged: (val) {
                        if (val == null) return;
                        setDialogState(() => current[port] = val);
                      },
                    ),
                  ],
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(_t('cancel')),
            ),
            FilledButton(
              onPressed: () async {
                Navigator.pop(ctx);
                await DolphinNetPlayService.sendCommand({
                  'kind': 'setPadMapping',
                  isWii ? 'wii' : 'gc': current,
                });
                await _pollState();
              },
              child: Text(_t('apply')),
            ),
          ],
        ),
      ),
    );
  }

  String _gameStatusLabel(String status) => switch (status) {
        'sameGame' => _t('statusSameGame'),
        'differentHash' => _t('statusDiffHash'),
        'differentRevision' => _t('statusDiffRev'),
        'differentRegion' => _t('statusDiffRegion'),
        'missing' || 'differentGame' => _t('statusMissing'),
        _ => _t('statusUnknown'),
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Row(
            children: [
              DolphinNetPlayIcon(
                size: 26,
                color: _room.active
                    ? Colors.greenAccent
                    : theme.colorScheme.primary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _room.active ? _t('lobbyTitle') : _t('menuTitle'),
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (_localVersion.isNotEmpty)
                      Text(
                        'Dolphin $_localVersion',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              IconButton(
                tooltip: _hudButtonHidden
                    ? _t('hudButtonHiddenShort')
                    : _t('hudButtonShownShort'),
                onPressed: _toggleHudButton,
                icon: Icon(
                  _hudButtonHidden ? Icons.visibility_off : Icons.visibility,
                ),
              ),
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ),
        if (!_available && !_loadingInit)
          Expanded(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(_t('unavailable'), textAlign: TextAlign.center),
              ),
            ),
          )
        else if (_loadingInit)
          const Expanded(child: Center(child: CircularProgressIndicator()))
        else if (_room.active)
          Expanded(child: _buildLobbyView(theme))
        else ...[
          TabBar(
            controller: _tabs,
            tabs: [
              Tab(text: _t('tabBrowse')),
              Tab(text: _t('tabJoin')),
              Tab(text: _t('tabHost')),
            ],
          ),
          Expanded(
            child: TabBarView(
              controller: _tabs,
              children: [
                _buildBrowseTab(theme),
                _buildJoinTab(theme),
                _buildHostTab(theme),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildBrowseTab(ThemeData theme) {
    final filtered = DolphinNetPlayService.filterSessions(
      _publicSessions,
      query: _searchCtrl.text,
      region: _filterRegion,
      hideInGame: _hideInGame,
      hideIncompatible: _hideIncompatible,
    );
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchCtrl,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search, size: 18),
                    hintText: _t('search'),
                    isDense: true,
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              DropdownButton<String>(
                value: _filterRegion,
                items: [
                  DropdownMenuItem(value: '', child: Text(_t('allRegions'))),
                  for (final r in _regions)
                    DropdownMenuItem(value: r.code, child: Text(r.code)),
                ],
                onChanged: (v) {
                  setState(() => _filterRegion = v ?? '');
                  _refreshPublicSessions();
                },
              ),
              IconButton(
                tooltip: _t('refresh'),
                onPressed: _loadingSessions ? null : _refreshPublicSessions,
                icon: _loadingSessions
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Wrap(
            spacing: 8,
            children: [
              FilterChip(
                label: Text(_t('hideInGame')),
                selected: _hideInGame,
                onSelected: (v) => setState(() => _hideInGame = v),
              ),
              FilterChip(
                label: Text(_t('hideIncompatible')),
                selected: _hideIncompatible,
                onSelected: (v) => setState(() => _hideIncompatible = v),
              ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      _loadingSessions
                          ? _t('loadingSessions')
                          : (_browseError.isNotEmpty
                              ? '${_t('indexFailed')} ($_browseError)'
                              : _t('noPublicSessions')),
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                  itemCount: filtered.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (_, i) {
                    final s = filtered[i];
                    return Card(
                      child: ListTile(
                        leading: Icon(
                          s.hasPassword ? Icons.lock : Icons.public,
                          color: s.versionCompatible
                              ? theme.colorScheme.primary
                              : Colors.orangeAccent,
                        ),
                        title: Text(
                          s.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '${s.gameId}\n${s.region} · ${s.playerCount} ${_t('playersShort')} · '
                          '${s.inGame ? _t('statusInGame') : _t('statusWaiting')} · '
                          '${s.versionCompatible ? '✓' : s.version}',
                        ),
                        isThreeLine: true,
                        trailing: FilledButton.tonal(
                          onPressed: _busy ? null : () => _joinPublicSession(s),
                          child: Text(_t('tabJoin')),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildJoinTab(ThemeData theme) => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            _t('versionNote'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _nickCtrl,
            maxLength: 30,
            decoration: InputDecoration(
              labelText: _t('nickname'),
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          SegmentedButton<bool>(
            segments: [
              ButtonSegment(value: true, label: Text(_t('traversalRecommended'))),
              ButtonSegment(value: false, label: Text(_t('directConnection'))),
            ],
            selected: {_joinUseTraversal},
            onSelectionChanged: (s) => setState(() => _joinUseTraversal = s.first),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _joinAddrCtrl,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: _joinUseTraversal ? _t('hostCode') : _t('hostAddress'),
              hintText: _joinUseTraversal ? 'a1b2c3d4' : '192.168.1.10',
              border: const OutlineInputBorder(),
            ),
          ),
          if (!_joinUseTraversal) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _joinPortCtrl,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: _t('port'),
                border: const OutlineInputBorder(),
              ),
            ),
          ],
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _busy
                ? null
                : () => _performJoin(
                      useTraversal: _joinUseTraversal,
                      address: _joinAddrCtrl.text,
                      port: int.tryParse(_joinPortCtrl.text.trim()) ?? 2626,
                    ),
            icon: const Icon(Icons.login),
            label: Text(_busy ? _t('connecting') : _t('joinButton')),
          ),
          const Divider(height: 28),
          SwitchListTile(
            title: Text(_t('hudButtonToggle')),
            subtitle: Text(
              _hudButtonHidden ? _t('hudButtonHidden') : _t('hudButtonShown'),
            ),
            value: !_hudButtonHidden,
            onChanged: (_) => _toggleHudButton(),
          ),
        ],
      );

  Widget _buildHostTab(ThemeData theme) => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_localGames.isEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                _t('noLocalGames'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            )
          else
            DropdownButtonFormField<String>(
              initialValue: _localGames.any((g) => g.path == _hostGamePath)
                  ? _hostGamePath
                  : _localGames.first.path,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: _t('game'),
                border: const OutlineInputBorder(),
              ),
              items: [
                for (final g in _localGames)
                  DropdownMenuItem(
                    value: g.path,
                    child: Text(
                      '[${g.system.toUpperCase()}] ${g.name}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (v) {
                if (v != null) setState(() => _hostGamePath = v);
              },
            ),
          const SizedBox(height: 12),
          TextField(
            controller: _nickCtrl,
            maxLength: 30,
            decoration: InputDecoration(
              labelText: _t('nickname'),
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          SegmentedButton<bool>(
            segments: [
              ButtonSegment(value: true, label: Text(_t('traversalRecommended'))),
              ButtonSegment(value: false, label: Text(_t('directConnection'))),
            ],
            selected: {_hostUseTraversal},
            onSelectionChanged: (s) => setState(() => _hostUseTraversal = s.first),
          ),
          if (!_hostUseTraversal) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _hostPortCtrl,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: _t('port'),
                border: const OutlineInputBorder(),
              ),
            ),
          ],
          const Divider(height: 24),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(_t('publishPublic')),
            value: _hostUseIndex,
            onChanged: (v) => setState(() => _hostUseIndex = v),
          ),
          if (_hostUseIndex) ...[
            TextField(
              controller: _roomNameCtrl,
              decoration: InputDecoration(
                labelText: _t('roomName'),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _regions.any((r) => r.code == _hostRegion)
                        ? _hostRegion
                        : 'EU',
                    decoration: InputDecoration(
                      labelText: _t('region'),
                      border: const OutlineInputBorder(),
                    ),
                    items: [
                      for (final r in _regions)
                        DropdownMenuItem(
                          value: r.code,
                          child: Text('${r.name} (${r.code})'),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => _hostRegion = v);
                    },
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _roomPassCtrl,
                    obscureText: true,
                    decoration: InputDecoration(
                      labelText: _t('passwordOptional'),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
              ],
            ),
          ],
          const Divider(height: 24),
          Row(
            children: [
              Expanded(child: Text('${_t('buffer')}: $_hostBuffer')),
              IconButton(
                onPressed: _hostBuffer > 0
                    ? () => setState(() => _hostBuffer--)
                    : null,
                icon: const Icon(Icons.remove_circle_outline),
              ),
              IconButton(
                onPressed: _hostBuffer < 100
                    ? () => setState(() => _hostBuffer++)
                    : null,
                icon: const Icon(Icons.add_circle_outline),
              ),
            ],
          ),
          DropdownButtonFormField<String>(
            initialValue: _hostNetworkMode,
            decoration: InputDecoration(
              labelText: _t('networkMode'),
              border: const OutlineInputBorder(),
            ),
            items: [
              DropdownMenuItem(value: 'fixeddelay', child: Text(_t('modeFixed'))),
              DropdownMenuItem(
                value: 'hostinputauthority',
                child: Text(_t('modeHostAuth')),
              ),
              DropdownMenuItem(value: 'golf', child: Text(_t('modeGolf'))),
            ],
            onChanged: (v) {
              if (v != null) setState(() => _hostNetworkMode = v);
            },
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(_t('syncSaves')),
            value: _hostSyncSaves,
            onChanged: (v) => setState(() => _hostSyncSaves = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(_t('syncCodes')),
            value: _hostSyncCodes,
            onChanged: (v) => setState(() => _hostSyncCodes = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(_t('strictSync')),
            value: _hostStrictSync,
            onChanged: (v) => setState(() => _hostStrictSync = v),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _busy || _localGames.isEmpty ? null : _performHost,
            icon: const Icon(Icons.add_circle_outline),
            label: Text(_busy ? _t('creatingRoom') : _t('hostButton')),
          ),
        ],
      );

  Widget _buildLobbyView(ThemeData theme) {
    final inviteCode = _room.useTraversal
        ? (_room.hostCode.isNotEmpty
            ? _room.hostCode
            : (_room.traversalState == 'failure'
                ? _t('traversalFailed')
                : _t('connecting')))
        : 'UDP ${_room.listenPort}';
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _room.useTraversal
                                ? _t('hostCode')
                                : _t('directPort'),
                            style: theme.textTheme.labelMedium,
                          ),
                          const SizedBox(height: 4),
                          SelectableText(
                            inviteCode,
                            style: theme.textTheme.headlineSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: _room.hostCode.isNotEmpty
                                  ? Colors.greenAccent
                                  : theme.colorScheme.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (_room.hostCode.isNotEmpty)
                      FilledButton.tonalIcon(
                        onPressed: () async {
                          await Clipboard.setData(
                            ClipboardData(text: _room.hostCode),
                          );
                          _snack('${_t('copied')}: ${_room.hostCode}');
                        },
                        icon: const Icon(Icons.copy, size: 18),
                        label: Text(_t('copyAndShare')),
                      )
                    else if (_room.traversalState == 'failure')
                      FilledButton.tonal(
                        onPressed: () => DolphinNetPlayService.sendCommand(
                          {'kind': 'reconnectTraversal'},
                        ),
                        child: Text(_t('refresh')),
                      ),
                  ],
                ),
                const Divider(height: 20),
                Text(
                  _room.selectedGameName.isNotEmpty
                      ? _room.selectedGameName
                      : _t('noGame'),
                  style: theme.textTheme.titleSmall,
                ),
                const SizedBox(height: 4),
                Text(
                  '${_gameStatusLabel(_room.selectedGameStatus)} · '
                  '${_room.indexAdded ? _t('listedPublic') : _t('privateRoom')}',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (_room.hosting && !_room.inGame)
              FilledButton.icon(
                onPressed: () async {
                  final (ok, err) = await DolphinNetPlayService.sendCommand(
                    {'kind': 'startGame'},
                  );
                  if (!ok && mounted) _snack(err.isNotEmpty ? err : 'Start failed');
                },
                icon: const Icon(Icons.play_arrow),
                label: Text(_t('startGame')),
              ),
            if (_room.inGame)
              FilledButton.tonalIcon(
                onPressed: () => DolphinNetPlayService.sendCommand(
                  {'kind': 'stopGame'},
                ),
                icon: const Icon(Icons.stop),
                label: Text(_t('stopGame')),
              ),
            if (_room.hosting)
              OutlinedButton.icon(
                onPressed: _openPadMappingDialog,
                icon: const Icon(Icons.sports_esports, size: 18),
                label: Text(_t('padMapping')),
              ),
            if (_room.hosting)
              OutlinedButton.icon(
                onPressed: () => DolphinNetPlayService.sendCommand({
                  'kind': _room.digestRunning ? 'abortDigest' : 'computeDigest',
                }),
                icon: const Icon(Icons.verified_outlined, size: 18),
                label: Text(
                  _room.digestRunning ? _t('abortMd5') : _t('verifyMd5'),
                ),
              ),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: theme.colorScheme.error,
              ),
              onPressed: () async {
                await DolphinNetPlayService.leaveRoom();
                await _pollState();
              },
              icon: const Icon(Icons.exit_to_app, size: 18),
              label: Text(_t('leaveRoom')),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(child: Text('${_t('buffer')}: ${_room.padBuffer}')),
            IconButton(
              onPressed: _room.padBuffer > 0
                  ? () => DolphinNetPlayService.sendCommand({
                        'kind': 'setBuffer',
                        'buffer': _room.padBuffer - 1,
                      })
                  : null,
              icon: const Icon(Icons.remove_circle_outline),
            ),
            IconButton(
              onPressed: _room.padBuffer < 100
                  ? () => DolphinNetPlayService.sendCommand({
                        'kind': 'setBuffer',
                        'buffer': _room.padBuffer + 1,
                      })
                  : null,
              icon: const Icon(Icons.add_circle_outline),
            ),
          ],
        ),
        Text(
          '${_t('sectionPlayers')} (${_room.players.length})',
          style: theme.textTheme.titleSmall,
        ),
        const SizedBox(height: 6),
        for (final p in _room.players)
          ListTile(
            dense: true,
            leading: Icon(p.isHost ? Icons.star : Icons.person),
            title: Text('${p.pid}. ${p.name}${p.isLocal ? ' (You)' : ''}'),
            subtitle: Text(
              '${p.ping} ms · ${p.mapping.isEmpty ? '—' : p.mapping} · ${_gameStatusLabel(p.gameStatus)}',
            ),
            trailing: _room.hosting && !p.isHost
                ? IconButton(
                    tooltip: _t('kick'),
                    onPressed: () => DolphinNetPlayService.sendCommand({
                      'kind': 'kickPlayer',
                      'pid': p.pid,
                    }),
                    icon: const Icon(Icons.person_remove_outlined),
                  )
                : null,
          ),
        const Divider(height: 20),
        Text(_t('sectionChat'), style: theme.textTheme.titleSmall),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _chatCtrl,
                decoration: InputDecoration(
                  hintText: _t('sendChat'),
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
                onSubmitted: (_) => _sendChat(),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(
              onPressed: _sendChat,
              icon: const Icon(Icons.send, size: 18),
            ),
          ],
        ),
        const SizedBox(height: 8),
        for (final msg in _room.chat.reversed.take(15))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text(
              msg.text,
              style: theme.textTheme.bodySmall?.copyWith(
                color: msg.kind == 'error'
                    ? theme.colorScheme.error
                    : (msg.kind == 'system'
                        ? theme.colorScheme.onSurfaceVariant
                        : theme.colorScheme.onSurface),
              ),
            ),
          ),
      ],
    );
  }

  Future<void> _sendChat() async {
    final text = _chatCtrl.text.trim();
    if (text.isEmpty) return;
    _chatCtrl.clear();
    await DolphinNetPlayService.sendCommand({'kind': 'chat', 'message': text});
    await _pollState();
  }
}
