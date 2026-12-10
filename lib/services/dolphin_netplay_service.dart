import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'dolphin_internal_v2_service.dart';
import 'diagnostics_directory.dart';
import 'logger_service.dart';

class DolphinNetPlayRegion {
  final String code;
  final String name;

  const DolphinNetPlayRegion({required this.code, required this.name});

  factory DolphinNetPlayRegion.fromMap(Map<Object?, Object?> map) =>
      DolphinNetPlayRegion(
        code: map['code']?.toString() ?? '',
        name: map['name']?.toString() ?? '',
      );

  static const List<DolphinNetPlayRegion> defaults = [
    DolphinNetPlayRegion(code: 'EU', name: 'Europe'),
    DolphinNetPlayRegion(code: 'NA', name: 'North America'),
    DolphinNetPlayRegion(code: 'SA', name: 'South America'),
    DolphinNetPlayRegion(code: 'EA', name: 'East Asia'),
    DolphinNetPlayRegion(code: 'CN', name: 'China'),
    DolphinNetPlayRegion(code: 'OC', name: 'Oceania'),
    DolphinNetPlayRegion(code: 'AF', name: 'Africa'),
  ];
}

class DolphinNetPlayLocalGame {
  final String path;
  final String system;
  final String gameId;
  final String name;
  final int revision;
  final String region;

  const DolphinNetPlayLocalGame({
    required this.path,
    required this.system,
    required this.gameId,
    required this.name,
    required this.revision,
    required this.region,
  });

  factory DolphinNetPlayLocalGame.fromMap(Map<Object?, Object?> map) =>
      DolphinNetPlayLocalGame(
        path: map['path']?.toString() ?? '',
        system: map['system']?.toString() ?? '',
        gameId: map['gameId']?.toString() ?? '',
        name: map['name']?.toString() ?? '',
        revision: (map['revision'] as num?)?.toInt() ?? 0,
        region: map['region']?.toString() ?? '',
      );
}

class DolphinNetPlaySessionEntry {
  final String name;
  final String region;
  final String method;
  final String serverId;
  final String gameId;
  final String version;
  final int playerCount;
  final int port;
  final bool hasPassword;
  final bool inGame;
  final bool versionCompatible;

  const DolphinNetPlaySessionEntry({
    required this.name,
    required this.region,
    required this.method,
    required this.serverId,
    required this.gameId,
    required this.version,
    required this.playerCount,
    required this.port,
    required this.hasPassword,
    required this.inGame,
    required this.versionCompatible,
  });

  bool get isTraversal => method != 'direct';

  factory DolphinNetPlaySessionEntry.fromMap(Map<Object?, Object?> map) =>
      DolphinNetPlaySessionEntry(
        name: map['name']?.toString() ?? '',
        region: map['region']?.toString() ?? '',
        method: map['method']?.toString() ?? 'traversal',
        serverId: map['serverId']?.toString() ?? '',
        gameId: map['gameId']?.toString() ?? '',
        version: map['version']?.toString() ?? '',
        playerCount: (map['playerCount'] as num?)?.toInt() ?? 0,
        port: (map['port'] as num?)?.toInt() ?? 2626,
        hasPassword: map['hasPassword'] == true,
        inGame: map['inGame'] == true,
        versionCompatible: map['versionCompatible'] == true,
      );
}

class DolphinNetPlayPlayer {
  final int pid;
  final String name;
  final String revision;
  final int ping;
  final String gameStatus;
  final bool isHost;
  final bool isLocal;
  final String mapping;

  const DolphinNetPlayPlayer({
    required this.pid,
    required this.name,
    required this.revision,
    required this.ping,
    required this.gameStatus,
    required this.isHost,
    required this.isLocal,
    required this.mapping,
  });

  factory DolphinNetPlayPlayer.fromMap(Map<Object?, Object?> map) =>
      DolphinNetPlayPlayer(
        pid: (map['pid'] as num?)?.toInt() ?? 0,
        name: map['name']?.toString() ?? 'Player',
        revision: map['revision']?.toString() ?? '',
        ping: (map['ping'] as num?)?.toInt() ?? 0,
        gameStatus: map['gameStatus']?.toString() ?? 'unknown',
        isHost: map['isHost'] == true,
        isLocal: map['isLocal'] == true,
        mapping: map['mapping']?.toString() ?? '',
      );
}

class DolphinNetPlayChatMessage {
  final int id;
  final int timestampMs;
  final String kind;
  final String text;

  const DolphinNetPlayChatMessage({
    required this.id,
    required this.timestampMs,
    required this.kind,
    required this.text,
  });

  factory DolphinNetPlayChatMessage.fromMap(Map<Object?, Object?> map) =>
      DolphinNetPlayChatMessage(
        id: (map['id'] as num?)?.toInt() ?? 0,
        timestampMs: (map['timestampMs'] as num?)?.toInt() ?? 0,
        kind: map['kind']?.toString() ?? 'chat',
        text: map['text']?.toString() ?? '',
      );
}

class DolphinNetPlayState {
  final bool active;
  final bool connected;
  final bool hosting;
  final bool inGame;
  final bool useTraversal;
  final String traversalState;
  final String traversalFailure;
  final String hostCode;
  final String externalAddress;
  final int listenPort;
  final bool indexAdded;
  final String indexError;
  final String lastError;
  final int localPid;
  final bool allPlayersHaveGame;
  final String selectedGameName;
  final String selectedGameId;
  final String selectedGamePath;
  final String selectedGameSystem;
  final String selectedGameStatus;
  final int padBuffer;
  final bool hostInputAuthority;
  final bool golfMode;
  final bool isGolfer;
  final String golferName;
  final bool bootPending;
  final String bootPendingPath;
  final String bootPendingSystem;
  final bool stopPending;
  final int desyncFrame;
  final String desyncPlayer;
  final bool digestRunning;
  final Map<String, String> digestResults;
  final List<DolphinNetPlayPlayer> players;
  final List<int> padMapping;
  final List<int> wiimoteMapping;
  final List<DolphinNetPlayChatMessage> chat;

  const DolphinNetPlayState({
    this.active = false,
    this.connected = false,
    this.hosting = false,
    this.inGame = false,
    this.useTraversal = true,
    this.traversalState = 'disconnected',
    this.traversalFailure = '',
    this.hostCode = '',
    this.externalAddress = '',
    this.listenPort = 0,
    this.indexAdded = false,
    this.indexError = '',
    this.lastError = '',
    this.localPid = 0,
    this.allPlayersHaveGame = false,
    this.selectedGameName = '',
    this.selectedGameId = '',
    this.selectedGamePath = '',
    this.selectedGameSystem = '',
    this.selectedGameStatus = 'unknown',
    this.padBuffer = 5,
    this.hostInputAuthority = false,
    this.golfMode = false,
    this.isGolfer = false,
    this.golferName = '',
    this.bootPending = false,
    this.bootPendingPath = '',
    this.bootPendingSystem = '',
    this.stopPending = false,
    this.desyncFrame = 0,
    this.desyncPlayer = '',
    this.digestRunning = false,
    this.digestResults = const {},
    this.players = const [],
    this.padMapping = const [0, 0, 0, 0],
    this.wiimoteMapping = const [0, 0, 0, 0],
    this.chat = const [],
  });

  factory DolphinNetPlayState.fromMap(Map<Object?, Object?> map) {
    final rawPlayers = map['players'] as List<Object?>? ?? const [];
    final rawChat = map['chat'] as List<Object?>? ?? const [];
    final rawPads = map['padMapping'] as List<Object?>? ?? const [0, 0, 0, 0];
    final rawWii = map['wiimoteMapping'] as List<Object?>? ?? const [0, 0, 0, 0];
    final rawDigests = map['digestResults'] as Map<Object?, Object?>? ?? const {};
    return DolphinNetPlayState(
      active: map['active'] == true,
      connected: map['connected'] == true,
      hosting: map['hosting'] == true,
      inGame: map['inGame'] == true,
      useTraversal: map['useTraversal'] != false,
      traversalState: map['traversalState']?.toString() ?? 'disconnected',
      traversalFailure: map['traversalFailure']?.toString() ?? '',
      hostCode: map['hostCode']?.toString() ?? '',
      externalAddress: map['externalAddress']?.toString() ?? '',
      listenPort: (map['listenPort'] as num?)?.toInt() ?? 0,
      indexAdded: map['indexAdded'] == true,
      indexError: map['indexError']?.toString() ?? '',
      lastError: map['lastError']?.toString() ?? '',
      localPid: (map['localPid'] as num?)?.toInt() ?? 0,
      allPlayersHaveGame: map['allPlayersHaveGame'] == true,
      selectedGameName: map['selectedGameName']?.toString() ?? '',
      selectedGameId: map['selectedGameId']?.toString() ?? '',
      selectedGamePath: map['selectedGamePath']?.toString() ?? '',
      selectedGameSystem: map['selectedGameSystem']?.toString() ?? '',
      selectedGameStatus: map['selectedGameStatus']?.toString() ?? 'unknown',
      padBuffer: (map['padBuffer'] as num?)?.toInt() ?? 5,
      hostInputAuthority: map['hostInputAuthority'] == true,
      golfMode: map['golfMode'] == true,
      isGolfer: map['isGolfer'] == true,
      golferName: map['golferName']?.toString() ?? '',
      bootPending: map['bootPending'] == true,
      bootPendingPath: map['bootPendingPath']?.toString() ?? '',
      bootPendingSystem: map['bootPendingSystem']?.toString() ?? '',
      stopPending: map['stopPending'] == true,
      desyncFrame: (map['desyncFrame'] as num?)?.toInt() ?? 0,
      desyncPlayer: map['desyncPlayer']?.toString() ?? '',
      digestRunning: map['digestRunning'] == true,
      digestResults: {
        for (final e in rawDigests.entries)
          e.key.toString(): e.value?.toString() ?? '',
      },
      players: [
        for (final item in rawPlayers)
          if (item is Map<Object?, Object?>) DolphinNetPlayPlayer.fromMap(item),
      ],
      padMapping: [
        for (var i = 0; i < 4; i++)
          i < rawPads.length ? ((rawPads[i] as num?)?.toInt() ?? 0) : 0,
      ],
      wiimoteMapping: [
        for (var i = 0; i < 4; i++)
          i < rawWii.length ? ((rawWii[i] as num?)?.toInt() ?? 0) : 0,
      ],
      chat: [
        for (final item in rawChat)
          if (item is Map<Object?, Object?>) DolphinNetPlayChatMessage.fromMap(item),
      ],
    );
  }
}

class DolphinNetPlayPreferences {
  final bool buttonHidden;
  final String nickname;
  final String region;
  final bool useTraversal;
  final int hostPort;
  final int connectPort;
  final String lastAddress;
  final String indexName;
  final bool useIndex;
  final int buffer;
  final String networkMode;
  final bool syncSaves;
  final bool writeSaves;
  final bool syncCodes;
  final bool strictSettingsSync;

  const DolphinNetPlayPreferences({
    this.buttonHidden = false,
    this.nickname = 'Player',
    this.region = 'EU',
    this.useTraversal = true,
    this.hostPort = 2626,
    this.connectPort = 2626,
    this.lastAddress = '',
    this.indexName = '',
    this.useIndex = false,
    this.buffer = 5,
    this.networkMode = 'fixeddelay',
    this.syncSaves = true,
    this.writeSaves = false,
    this.syncCodes = true,
    this.strictSettingsSync = false,
  });

  factory DolphinNetPlayPreferences.fromMap(Map<Object?, Object?> map) =>
      DolphinNetPlayPreferences(
        buttonHidden: map['buttonHidden'] == true,
        nickname: (map['nickname']?.toString().trim().isNotEmpty == true)
            ? map['nickname'].toString().trim()
            : 'Player',
        region: (map['region']?.toString().isNotEmpty == true)
            ? map['region'].toString()
            : 'EU',
        useTraversal: map['useTraversal'] != false,
        hostPort: ((map['hostPort'] as num?)?.toInt() ?? 2626).clamp(1, 65535),
        connectPort:
            ((map['connectPort'] as num?)?.toInt() ?? 2626).clamp(1, 65535),
        lastAddress: map['lastAddress']?.toString() ?? '',
        indexName: map['indexName']?.toString() ?? '',
        useIndex: map['useIndex'] == true,
        buffer: ((map['buffer'] as num?)?.toInt() ?? 5).clamp(0, 100),
        networkMode: map['networkMode']?.toString() ?? 'fixeddelay',
        syncSaves: map['syncSaves'] != false,
        writeSaves: map['writeSaves'] == true,
        syncCodes: map['syncCodes'] != false,
        strictSettingsSync: map['strictSettingsSync'] == true,
      );
}

class DolphinNetPlayIndexResult {
  final bool ok;
  final String error;
  final String localVersion;
  final List<DolphinNetPlaySessionEntry> sessions;

  const DolphinNetPlayIndexResult({
    required this.ok,
    required this.error,
    required this.localVersion,
    required this.sessions,
  });

  factory DolphinNetPlayIndexResult.fromMap(Map<Object?, Object?> map) {
    final raw = map['sessions'] as List<Object?>? ?? const [];
    return DolphinNetPlayIndexResult(
      ok: map['ok'] == true,
      error: map['error']?.toString() ?? '',
      localVersion: map['localVersion']?.toString() ?? '',
      sessions: [
        for (final item in raw)
          if (item is Map<Object?, Object?>)
            DolphinNetPlaySessionEntry.fromMap(item),
      ],
    );
  }
}

class DolphinNetPlayReadyResult {
  final bool available;
  final int abi;
  final String version;
  final List<DolphinNetPlayRegion> regions;
  final List<DolphinNetPlayLocalGame> games;
  final DolphinNetPlayState state;
  final DolphinNetPlayPreferences preferences;

  const DolphinNetPlayReadyResult({
    required this.available,
    required this.abi,
    required this.version,
    required this.regions,
    required this.games,
    required this.state,
    required this.preferences,
  });
}

/// Bridge and pure filter helpers for DolphiniOS Netplay.
class DolphinNetPlayService {
  DolphinNetPlayService._();

  static const MethodChannel _channel = MethodChannel(
    'neostation/dolphin_internal',
  );
  static final _log = LoggerService.instance;

  /// Pure client-side filtering for public Netplay sessions.
  static List<DolphinNetPlaySessionEntry> filterSessions(
    List<DolphinNetPlaySessionEntry> sessions, {
    String query = '',
    String region = '',
    bool hideInGame = false,
    bool hideIncompatible = false,
    bool hidePassword = false,
  }) {
    final q = query.trim().toLowerCase();
    return sessions.where((s) {
      if (hideInGame && s.inGame) return false;
      if (hideIncompatible && !s.versionCompatible) return false;
      if (hidePassword && s.hasPassword) return false;
      if (region.isNotEmpty && s.region != region) return false;
      if (q.isNotEmpty &&
          !s.name.toLowerCase().contains(q) &&
          !s.gameId.toLowerCase().contains(q)) {
        return false;
      }
      return true;
    }).toList(growable: false);
  }

  /// Validates host/join parameters before invoking the native core.
  static String? validateJoin({
    required bool useTraversal,
    required String address,
    required int port,
  }) {
    final trimmed = address.trim();
    if (trimmed.isEmpty) return 'missingAddress';
    if (!useTraversal && (port < 1 || port > 65535)) return 'invalidPort';
    return null;
  }

  static Future<DolphinNetPlayReadyResult> ensureReady() async {
    if (!Platform.isIOS) {
      return const DolphinNetPlayReadyResult(
        available: false,
        abi: 0,
        version: '',
        regions: DolphinNetPlayRegion.defaults,
        games: [],
        state: DolphinNetPlayState(),
        preferences: DolphinNetPlayPreferences(),
      );
    }
    try {
      await DolphinInternalV2Service.ensureLayout();
      final root = await DolphinInternalV2Service.rootDirectory();
      final systemDirectory = p.join(
        p.dirname(Platform.resolvedExecutable),
        'Sys',
      );
      final logs = await DiagnosticsDirectory.directory(system: 'Dolphin');
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'netplayEnsureReady',
        {
          'userDirectory': p.join(root.path, 'User'),
          'systemDirectory': systemDirectory,
          'gcDirectory': p.join(root.path, 'Library', 'gc'),
          'wiiDirectory': p.join(root.path, 'Library', 'wii'),
          'logPath': p.join(logs.path, 'dolphin-persistent.jsonl'),
        },
      );
      if (raw == null || raw['available'] != true) {
        return const DolphinNetPlayReadyResult(
          available: false,
          abi: 0,
          version: '',
          regions: DolphinNetPlayRegion.defaults,
          games: [],
          state: DolphinNetPlayState(),
          preferences: DolphinNetPlayPreferences(),
        );
      }
      final verMap = raw['version'] as Map<Object?, Object?>? ?? const {};
      final rawRegions = verMap['regions'] as List<Object?>? ?? const [];
      final rawGames = raw['games'] as List<Object?>? ?? const [];
      final rawState = raw['state'] as Map<Object?, Object?>? ?? const {};
      final rawPrefs = raw['preferences'] as Map<Object?, Object?>? ?? const {};
      return DolphinNetPlayReadyResult(
        available: true,
        abi: (raw['abi'] as num?)?.toInt() ?? 1,
        version: verMap['version']?.toString() ?? '',
        regions: rawRegions.isEmpty
            ? DolphinNetPlayRegion.defaults
            : [
                for (final r in rawRegions)
                  if (r is Map<Object?, Object?>) DolphinNetPlayRegion.fromMap(r),
              ],
        games: [
          for (final g in rawGames)
            if (g is Map<Object?, Object?>) DolphinNetPlayLocalGame.fromMap(g),
        ],
        state: DolphinNetPlayState.fromMap(rawState),
        preferences: DolphinNetPlayPreferences.fromMap(rawPrefs),
      );
    } catch (error) {
      _log.w('Dolphin Netplay ensureReady failed: $error');
      return const DolphinNetPlayReadyResult(
        available: false,
        abi: 0,
        version: '',
        regions: DolphinNetPlayRegion.defaults,
        games: [],
        state: DolphinNetPlayState(),
        preferences: DolphinNetPlayPreferences(),
      );
    }
  }

  static Future<DolphinNetPlayIndexResult> fetchPublicSessions({
    String region = '',
  }) async {
    if (!Platform.isIOS) {
      return const DolphinNetPlayIndexResult(
        ok: false,
        error: 'ios_only',
        localVersion: '',
        sessions: [],
      );
    }
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'netplayIndexList',
      {if (region.isNotEmpty) 'region': region},
    );
    if (raw == null) {
      return const DolphinNetPlayIndexResult(
        ok: false,
        error: 'NO_RESPONSE',
        localVersion: '',
        sessions: [],
      );
    }
    return DolphinNetPlayIndexResult.fromMap(raw);
  }

  static Future<String?> decryptSessionId({
    required String serverId,
    required String password,
  }) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'netplayDecryptSessionId',
      {'serverId': serverId, 'password': password},
    );
    if (raw == null || raw['ok'] != true) return null;
    final id = raw['serverId']?.toString() ?? '';
    return id.isEmpty ? null : id;
  }

  static Future<(bool ok, String error)> hostRoom({
    required String gamePath,
    required String nickname,
    required bool useTraversal,
    required int port,
    required bool useIndex,
    required String indexName,
    required String indexRegion,
    required String indexPassword,
    required int buffer,
    required String networkMode,
    required bool syncSaves,
    required bool writeSaves,
    required bool syncCodes,
    required bool strictSettingsSync,
  }) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'netplayHost',
      {
        'gamePath': gamePath,
        'nickname': nickname.trim().isEmpty ? 'Player' : nickname.trim(),
        'useTraversal': useTraversal,
        'port': port,
        'useIndex': useIndex,
        'indexName': indexName.trim(),
        'indexRegion': indexRegion,
        'indexPassword': indexPassword,
        'buffer': buffer.clamp(0, 100),
        'networkMode': networkMode,
        'syncSaves': syncSaves,
        'writeSaves': writeSaves,
        'syncCodes': syncCodes,
        'strictSettingsSync': strictSettingsSync,
      },
    );
    if (raw == null) return (false, 'unavailable');
    return (raw['ok'] == true, raw['error']?.toString() ?? '');
  }

  static Future<(bool ok, String error)> joinRoom({
    required bool useTraversal,
    required String address,
    required int port,
    required String nickname,
  }) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'netplayJoin',
      {
        'useTraversal': useTraversal,
        'address': address.trim(),
        'port': port,
        'nickname': nickname.trim().isEmpty ? 'Player' : nickname.trim(),
      },
    );
    if (raw == null) return (false, 'unavailable');
    return (raw['ok'] == true, raw['error']?.toString() ?? '');
  }

  static Future<DolphinNetPlayState> readState() async {
    if (!Platform.isIOS) return const DolphinNetPlayState();
    final raw = await _channel.invokeMapMethod<Object?, Object?>('netplayState');
    if (raw == null) return const DolphinNetPlayState();
    return DolphinNetPlayState.fromMap(raw);
  }

  static Future<(bool ok, String error)> sendCommand(
    Map<String, Object?> command,
  ) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'netplayCommand',
      command,
    );
    if (raw == null) return (false, 'unavailable');
    return (raw['ok'] == true, raw['error']?.toString() ?? '');
  }

  static Future<bool> leaveRoom() async {
    if (!Platform.isIOS) return false;
    return await _channel.invokeMethod<bool>('netplayLeave') ?? false;
  }

  static Future<bool> setButtonHidden(bool hidden) async {
    if (!Platform.isIOS) return hidden;
    return await _channel.invokeMethod<bool>(
          'setNetplayButtonHidden',
          {'hidden': hidden},
        ) ??
        hidden;
  }
}
