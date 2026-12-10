import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:libretro_internal_bridge/libretro_internal_bridge.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/game_model.dart';
import 'libretro_core_catalog.dart';

/// Role of a Netplay launch into the embedded libretro host.
enum LibretroNetplayRole {
  host('host'),
  client('client'),
  spectator('spectator');

  const LibretroNetplayRole(this.wireValue);
  final String wireValue;
}

/// Official RetroArch MITM relay regions plus a custom relay option.
enum LibretroNetplayRelayServer {
  madrid('madrid', 'netplayRelayMadrid'),
  nyc('nyc', 'netplayRelayNyc'),
  saopaulo('saopaulo', 'netplayRelaySaoPaulo'),
  singapore('singapore', 'netplayRelaySingapore'),
  custom('custom', 'netplayRelayCustom');

  const LibretroNetplayRelayServer(this.handle, this.labelKey);

  final String handle;
  final String labelKey;

  static LibretroNetplayRelayServer fromHandle(String? raw) {
    final normalized = (raw ?? '').trim().toLowerCase();
    for (final value in values) {
      if (value.handle == normalized) return value;
    }
    return LibretroNetplayRelayServer.madrid;
  }
}

/// One active RetroArch-compatible Netplay room (public lobby or LAN).
class LibretroNetplayRoom {
  const LibretroNetplayRoom({
    required this.username,
    required this.gameName,
    required this.coreName,
    required this.coreVersion,
    required this.ip,
    required this.port,
    this.id = 0,
    this.country = '',
    this.gameCrc = '',
    this.subsystemName = 'N/A',
    this.retroarchVersion = '',
    this.frontend = '',
    this.mitmIp = '',
    this.mitmPort = 0,
    this.mitmSession = '',
    this.hostMethod = 0,
    this.hasPassword = false,
    this.hasSpectatePassword = false,
    this.connectable = true,
    this.isLan = false,
    this.playerCount = -1,
    this.spectatorCount = -1,
  });

  final int id;
  final String username;
  final String country;
  final String gameName;
  final String gameCrc;
  final String coreName;
  final String coreVersion;
  final String subsystemName;
  final String retroarchVersion;
  final String frontend;
  final String ip;
  final int port;
  final String mitmIp;
  final int mitmPort;
  final String mitmSession;
  final int hostMethod;
  final bool hasPassword;
  final bool hasSpectatePassword;
  final bool connectable;
  final bool isLan;
  final int playerCount;
  final int spectatorCount;

  /// True when the room is reachable through a RetroArch MITM relay tunnel.
  bool get usesRelay =>
      mitmIp.isNotEmpty && mitmPort > 0 && mitmSession.length == 16;

  String get effectiveHost => usesRelay ? mitmIp : ip;
  int get effectivePort =>
      usesRelay ? mitmPort : (port > 0 ? port : LibretroNetplayService.defaultPort);

  /// Embedded RewindBox core id matching [coreName], or null when not bundled.
  String? get matchedCoreId => LibretroNetplayService.resolveCoreId(coreName);

  /// Parses one entry of `GET http://lobby.libretro.com/list/`.
  static LibretroNetplayRoom? fromLobbyJson(Object? raw) {
    if (raw is! Map) return null;
    final fields = raw['fields'] is Map ? raw['fields'] as Map : raw;
    final coreName = _str(fields['core_name']);
    final gameName = _str(fields['game_name']);
    if (coreName.isEmpty && gameName.isEmpty) return null;
    return LibretroNetplayRoom(
      id: _int(fields['id'], 0),
      username: _str(fields['username']),
      country: _str(fields['country']),
      gameName: gameName,
      gameCrc: _str(fields['game_crc']),
      coreName: coreName,
      coreVersion: _str(fields['core_version']),
      subsystemName: _str(fields['subsystem_name'], 'N/A'),
      retroarchVersion: _str(fields['retroarch_version']),
      frontend: _str(fields['frontend']),
      ip: _str(fields['ip']),
      port: _int(fields['port'], LibretroNetplayService.defaultPort),
      mitmIp: _str(fields['mitm_ip']),
      mitmPort: _int(fields['mitm_port'], 0),
      mitmSession: _str(fields['mitm_session']),
      hostMethod: _int(fields['host_method'], 0),
      hasPassword: _bool(fields['has_password'], false),
      hasSpectatePassword: _bool(fields['has_spectate_password'], false),
      connectable: _bool(fields['connectable'], true),
      isLan: false,
      playerCount: _int(fields['player_count'], -1),
      spectatorCount: _int(fields['spectator_count'], -1),
    );
  }

  /// Parses one entry returned by `LibretroInternalBridge.netplayDiscoverLan`.
  static LibretroNetplayRoom? fromNativeMap(Map<String, dynamic> map) {
    final coreName = _str(map['coreName']);
    final gameName = _str(map['gameName']);
    final ip = _str(map['ip']);
    if (ip.isEmpty && coreName.isEmpty) return null;
    return LibretroNetplayRoom(
      id: _int(map['id'], 0),
      username: _str(map['username']),
      country: _str(map['country']),
      gameName: gameName,
      gameCrc: _str(map['gameCRC']),
      coreName: coreName,
      coreVersion: _str(map['coreVersion']),
      subsystemName: _str(map['subsystemName'], 'N/A'),
      retroarchVersion: _str(map['retroarchVersion']),
      frontend: _str(map['frontend']),
      ip: ip,
      port: _int(map['port'], LibretroNetplayService.defaultPort),
      mitmIp: _str(map['mitmIP']),
      mitmPort: _int(map['mitmPort'], 0),
      mitmSession: _str(map['mitmSession']),
      hostMethod: _int(map['hostMethod'], 0),
      hasPassword: _bool(map['hasPassword'], false),
      hasSpectatePassword: _bool(map['hasSpectatePassword'], false),
      connectable: _bool(map['connectable'], true),
      isLan: _bool(map['isLan'], true),
      playerCount: _int(map['playerCount'], 1),
      spectatorCount: _int(map['spectatorCount'], 0),
    );
  }

  static String _str(Object? v, [String fallback = '']) =>
      v is String ? v : fallback;

  static int _int(Object? v, int fallback) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v) ?? fallback;
    return fallback;
  }

  static bool _bool(Object? v, bool fallback) {
    if (v is bool) return v;
    if (v is num) return v != 0;
    if (v is String) {
      final lower = v.toLowerCase();
      if (lower == 'true' || lower == '1') return true;
      if (lower == 'false' || lower == '0') return false;
    }
    return fallback;
  }
}

/// Parameters forwarded to the native libretro host on launch to immediately
/// host or join a RetroArch-compatible Netplay room.
class LibretroNetplayLaunchConfig {
  const LibretroNetplayLaunchConfig({
    required this.role,
    required this.nickname,
    this.hostAddress = '',
    this.port = LibretroNetplayService.defaultPort,
    this.useRelay = true,
    this.relayServer = LibretroNetplayRelayServer.madrid,
    this.customRelayAddress = '',
    this.mitmSession = '',
    this.password = '',
    this.spectatePassword = '',
    this.publicRoom = true,
    this.allowSpectators = true,
    this.allowPausing = true,
    this.maxPlayers = 2,
    this.inputLatencyFrames = 1,
    this.coreIdOverride,
  });

  final LibretroNetplayRole role;
  final String nickname;
  final String hostAddress;
  final int port;
  final bool useRelay;
  final LibretroNetplayRelayServer relayServer;
  final String customRelayAddress;
  final String mitmSession;
  final String password;
  final String spectatePassword;
  final bool publicRoom;
  final bool allowSpectators;
  final bool allowPausing;
  final int maxPlayers;
  final int inputLatencyFrames;

  /// Optional core override (for instance when joining a room running an
  /// alternative bundled core such as `mesen` or `picodrive`).
  final String? coreIdOverride;

  Map<String, Object?> toNativeMap() => <String, Object?>{
        'role': role.wireValue,
        'nickname': nickname.trim().isEmpty ? 'RewindBox' : nickname.trim(),
        'hostAddress': hostAddress.trim(),
        'port': port > 0 && port <= 65535 ? port : LibretroNetplayService.defaultPort,
        'useRelay': useRelay,
        'relayServer': relayServer.handle,
        'customRelayAddress': customRelayAddress.trim(),
        'mitmSession': mitmSession.trim(),
        'password': password,
        'spectatePassword': spectatePassword,
        'publicRoom': publicRoom,
        'allowSpectators': allowSpectators,
        'allowPausing': allowPausing,
        'maxPlayers': maxPlayers.clamp(2, 4),
        'inputLatencyFrames': inputLatencyFrames.clamp(0, 6),
      };
}

/// Decoded `RBN1:` RewindBox Netplay invite code.
class LibretroNetplayInvite {
  const LibretroNetplayInvite({
    required this.host,
    required this.port,
    this.mitmSession = '',
    this.coreId = '',
    this.coreName = '',
    this.gameName = '',
    this.contentCrc = '',
    this.hasPassword = false,
  });

  final String host;
  final int port;
  final String mitmSession;
  final String coreId;
  final String coreName;
  final String gameName;
  final String contentCrc;
  final bool hasPassword;

  bool get usesRelay => mitmSession.length == 16;

  String encode() {
    final payload = <String, Object?>{
      'h': host,
      'p': port > 0 && port <= 65535 ? port : LibretroNetplayService.defaultPort,
      if (mitmSession.isNotEmpty) 'm': mitmSession,
      if (coreId.isNotEmpty) 'c': coreId,
      if (coreName.isNotEmpty) 'cn': coreName,
      if (gameName.isNotEmpty) 'g': gameName,
      if (contentCrc.isNotEmpty) 'crc': contentCrc,
      if (hasPassword) 'pw': true,
    };
    final encoded = base64UrlEncode(utf8.encode(jsonEncode(payload)))
        .replaceAll('=', '');
    return 'RBN1:$encoded';
  }

  static LibretroNetplayInvite? tryDecode(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith('RBN1:')) return null;
    try {
      final body = base64Url.normalize(trimmed.substring(5));
      final parsed = jsonDecode(utf8.decode(base64Url.decode(body)));
      if (parsed is! Map) return null;
      final host = parsed['h'] is String ? (parsed['h'] as String).trim() : '';
      if (host.isEmpty) return null;
      final portRaw = parsed['p'];
      final port = portRaw is num
          ? portRaw.toInt()
          : LibretroNetplayService.defaultPort;
      return LibretroNetplayInvite(
        host: host,
        port: port > 0 && port <= 65535 ? port : LibretroNetplayService.defaultPort,
        mitmSession: parsed['m'] is String ? (parsed['m'] as String).trim() : '',
        coreId: parsed['c'] is String ? (parsed['c'] as String).trim() : '',
        coreName: parsed['cn'] is String ? (parsed['cn'] as String).trim() : '',
        gameName: parsed['g'] is String ? (parsed['g'] as String).trim() : '',
        contentCrc: parsed['crc'] is String ? (parsed['crc'] as String).trim() : '',
        hasPassword: parsed['pw'] == true,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Persisted Netplay user preferences (Flutter + native HUD button visibility).
class LibretroNetplayPreferences {
  const LibretroNetplayPreferences({
    this.nickname = 'RewindBox',
    this.publicRoom = true,
    this.useRelay = true,
    this.relayServer = LibretroNetplayRelayServer.madrid,
    this.customRelayAddress = '',
    this.maxPlayers = 2,
    this.inputLatencyFrames = 1,
    this.hideInGameButton = false,
  });

  final String nickname;
  final bool publicRoom;
  final bool useRelay;
  final LibretroNetplayRelayServer relayServer;
  final String customRelayAddress;
  final int maxPlayers;
  final int inputLatencyFrames;
  final bool hideInGameButton;

  LibretroNetplayPreferences copyWith({
    String? nickname,
    bool? publicRoom,
    bool? useRelay,
    LibretroNetplayRelayServer? relayServer,
    String? customRelayAddress,
    int? maxPlayers,
    int? inputLatencyFrames,
    bool? hideInGameButton,
  }) =>
      LibretroNetplayPreferences(
        nickname: nickname ?? this.nickname,
        publicRoom: publicRoom ?? this.publicRoom,
        useRelay: useRelay ?? this.useRelay,
        relayServer: relayServer ?? this.relayServer,
        customRelayAddress: customRelayAddress ?? this.customRelayAddress,
        maxPlayers: maxPlayers ?? this.maxPlayers,
        inputLatencyFrames: inputLatencyFrames ?? this.inputLatencyFrames,
        hideInGameButton: hideInGameButton ?? this.hideInGameButton,
      );
}

/// RetroArch Lobby browsing, LAN room discovery, invite code codec, preferences
/// persistence, and ROM/core matching across all 35 embedded Libretro cores.
abstract final class LibretroNetplayService {
  static const int defaultPort = 55435;
  static final Uri defaultLobbyListUri =
      Uri.parse('http://lobby.libretro.com/list/');

  static const String _prefNickname = 'libretro_netplay_nickname_v1';
  static const String _prefPublicRoom = 'libretro_netplay_public_room_v1';
  static const String _prefUseRelay = 'libretro_netplay_use_relay_v1';
  static const String _prefRelayServer = 'libretro_netplay_relay_server_v1';
  static const String _prefCustomRelay = 'libretro_netplay_custom_relay_v1';
  static const String _prefMaxPlayers = 'libretro_netplay_max_players_v1';
  static const String _prefInputLatency = 'libretro_netplay_input_latency_v1';
  static const String _prefHideButton = 'libretro_netplay_hide_button_v1';

  /// Aliases reported by upstream RetroArch cores in `lobby.libretro.com`
  /// (`retro_get_system_info().library_name`) mapped to RewindBox core IDs.
  static const Map<String, String> _coreAliases = <String, String>{
    'nestopia': 'nestopia',
    'nestopiaue': 'nestopia',
    'mesen': 'mesen',
    'snes9x': 'snes9x',
    'snes9x2010': 'snes9x',
    'gambatte': 'gambatte',
    'mgba': 'mgba',
    'genesisplusgx': 'genesis_plus_gx',
    'genesisplusgxwide': 'genesis_plus_gx_wide',
    'picodrive': 'picodrive',
    'finalburnneo': 'fbneo',
    'fbneo': 'fbneo',
    'desmume': 'desmume',
    'mupen64plusnext': 'mupen64plus_next',
    'mupen64plusnextgles3': 'mupen64plus_next',
    'beetlepsxhw': 'mednafen_psx_hw',
    'mednafenpsxhw': 'mednafen_psx_hw',
    'beetlepsx': 'mednafen_psx',
    'mednafenpsx': 'mednafen_psx',
    'ppsspp': 'ppsspp',
    'azahar': 'azahar',
    'citra': 'azahar',
    'beetlepcefast': 'mednafen_pce_fast',
    'beetlepce': 'mednafen_pce_fast',
    'mednafenpcefast': 'mednafen_pce_fast',
    'beetlewonderswan': 'mednafen_wswan',
    'beetlecygne': 'mednafen_wswan',
    'mednafenwswan': 'mednafen_wswan',
    'beetleneopop': 'mednafen_ngp',
    'mednafenngp': 'mednafen_ngp',
    'handy': 'handy',
    'beetlevb': 'mednafen_vb',
    'mednafenvb': 'mednafen_vb',
    'stella': 'stella',
    'stella2014': 'stella',
    'prosystem': 'prosystem',
    'a5200': 'a5200',
    'atari5200': 'a5200',
    'gearcoleco': 'gearcoleco',
    'pokemini': 'pokemini',
    'gw': 'gw',
    'handheldelectronic': 'gw',
    'sameduck': 'sameduck',
    'potator': 'potator',
    'ardens': 'ardens',
    'wasm4': 'wasm4',
    'uzem': 'uzem',
    'freechaf': 'freechaf',
    'freeintv': 'freeintv',
    'o2em': 'o2em',
    'beetlepcfx': 'mednafen_pcfx',
    'mednafenpcfx': 'mednafen_pcfx',
  };

  static String _normalizeToken(String raw) =>
      raw.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

  /// Maps a RetroArch lobby `core_name` (or core id) to one of RewindBox's
  /// bundled Libretro cores, or null if not bundled.
  static String? resolveCoreId(String coreName) {
    final trimmed = coreName.trim();
    if (trimmed.isEmpty) return null;
    if (LibretroCoreCatalog.cores.containsKey(trimmed)) return trimmed;
    final token = _normalizeToken(trimmed);
    if (token.isEmpty) return null;
    final aliased = _coreAliases[token];
    if (aliased != null && LibretroCoreCatalog.cores.containsKey(aliased)) {
      return aliased;
    }
    for (final core in LibretroCoreCatalog.cores.values) {
      if (_normalizeToken(core.id) == token ||
          _normalizeToken(core.displayName) == token) {
        return core.id;
      }
    }
    return null;
  }

  /// True when [room] uses one of the bundled cores configured for [systemKey].
  static bool roomMatchesSystem(LibretroNetplayRoom room, String systemKey) {
    final matched = room.matchedCoreId;
    if (matched == null) return false;
    final binding = LibretroCoreCatalog.bindingFor(systemKey);
    if (binding == null) return false;
    return binding.coreId == matched || binding.alternatives.contains(matched);
  }

  /// Normalizes a ROM/game title for fuzzy matching against RetroArch lobby
  /// room names (strips file extensions, parenthetical region tags, brackets).
  static String normalizeGameTitle(String raw) {
    var value = raw.trim();
    if (value.isEmpty) return '';
    // Strip common ROM extensions if present.
    final dot = value.lastIndexOf('.');
    if (dot > 0 && value.length - dot <= 5) {
      value = value.substring(0, dot);
    }
    value = value
        .replaceAll(RegExp(r'\([^)]*\)'), ' ')
        .replaceAll(RegExp(r'\[[^\]]*\]'), ' ')
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
        .trim();
    return value;
  }

  /// Finds the best local ROM in [games] matching [room]'s game name.
  static GameModel? matchGameForRoom(
    LibretroNetplayRoom room,
    List<GameModel> games,
  ) {
    return matchGameByTitle(room.gameName, games);
  }

  /// Finds the best local ROM in [games] matching [gameTitle].
  static GameModel? matchGameByTitle(
    String gameTitle,
    List<GameModel> games,
  ) {
    final target = normalizeGameTitle(gameTitle);
    if (target.isEmpty || games.isEmpty) return null;
    GameModel? substringCandidate;
    for (final game in games) {
      final candidates = <String>[
        normalizeGameTitle(game.name),
        normalizeGameTitle(game.realname),
        normalizeGameTitle(path.basenameWithoutExtension(game.romname)),
      ];
      for (final c in candidates) {
        if (c.isEmpty) continue;
        if (c == target) return game;
        if (substringCandidate == null &&
            target.length >= 4 &&
            c.length >= 4 &&
            (c.contains(target) || target.contains(c))) {
          substringCandidate = game;
        }
      }
    }
    return substringCandidate;
  }

  /// Parses `RBN1:...` invite codes OR `host[:port]` strings into connection
  /// coordinates. Returns null when empty or malformed.
  static ({
    String host,
    int port,
    String mitmSession,
    String coreId,
    String gameName,
    bool hasPassword,
  })? parseJoinTarget(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return null;
    final invite = LibretroNetplayInvite.tryDecode(trimmed);
    if (invite != null) {
      return (
        host: invite.host,
        port: invite.port,
        mitmSession: invite.mitmSession,
        coreId: invite.coreId,
        gameName: invite.gameName,
        hasPassword: invite.hasPassword,
      );
    }
    var host = trimmed;
    var port = defaultPort;
    final lastColon = trimmed.lastIndexOf(':');
    if (lastColon > 0 && lastColon < trimmed.length - 1) {
      final parsed = int.tryParse(trimmed.substring(lastColon + 1));
      if (parsed != null && parsed > 0 && parsed <= 65535) {
        host = trimmed.substring(0, lastColon).trim();
        port = parsed;
      }
    }
    if (host.isEmpty) return null;
    return (
      host: host,
      port: port,
      mitmSession: '',
      coreId: '',
      gameName: '',
      hasPassword: false,
    );
  }

  /// Fetches live public rooms from `http://lobby.libretro.com/list/`.
  static Future<List<LibretroNetplayRoom>> fetchPublicRooms({
    http.Client? client,
    Uri? lobbyUri,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final ownedClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      final response = await httpClient
          .get(
            lobbyUri ?? defaultLobbyListUri,
            headers: const <String, String>{'User-Agent': 'RetroArch'},
          )
          .timeout(timeout);
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! List) return const <LibretroNetplayRoom>[];
      final rooms = <LibretroNetplayRoom>[];
      for (final entry in decoded) {
        final room = LibretroNetplayRoom.fromLobbyJson(entry);
        if (room != null) rooms.add(room);
      }
      return rooms;
    } finally {
      if (ownedClient) httpClient.close();
    }
  }

  /// Discovers LAN Netplay rooms via the native iOS UDP 55435 responder query.
  static Future<List<LibretroNetplayRoom>> discoverLanRooms({
    double timeoutSeconds = 1.0,
  }) async {
    final raw = await LibretroInternalBridge.netplayDiscoverLan(
      timeoutSeconds: timeoutSeconds,
    );
    return raw
        .map(LibretroNetplayRoom.fromNativeMap)
        .whereType<LibretroNetplayRoom>()
        .toList(growable: false);
  }

  /// Loads persisted Netplay preferences (reconciling HUD button visibility
  /// with native `NSUserDefaults` when available).
  static Future<LibretroNetplayPreferences> loadPreferences({
    bool syncNative = true,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    var hideButton = prefs.getBool(_prefHideButton) ?? false;
    if (syncNative) {
      final nativeHidden = await LibretroInternalBridge.netplayGetButtonHidden();
      if (prefs.containsKey(_prefHideButton)) {
        if (nativeHidden != hideButton) {
          // Prefer native value when user toggled inside the in-game menu.
          hideButton = nativeHidden;
          await prefs.setBool(_prefHideButton, hideButton);
        }
      } else {
        hideButton = nativeHidden;
      }
    }
    return LibretroNetplayPreferences(
      nickname: prefs.getString(_prefNickname) ?? 'RewindBox',
      publicRoom: prefs.getBool(_prefPublicRoom) ?? true,
      useRelay: prefs.getBool(_prefUseRelay) ?? true,
      relayServer: LibretroNetplayRelayServer.fromHandle(
        prefs.getString(_prefRelayServer),
      ),
      customRelayAddress: prefs.getString(_prefCustomRelay) ?? '',
      maxPlayers: (prefs.getInt(_prefMaxPlayers) ?? 2).clamp(2, 4),
      inputLatencyFrames: (prefs.getInt(_prefInputLatency) ?? 1).clamp(0, 6),
      hideInGameButton: hideButton,
    );
  }

  static Future<void> savePreferences(
    LibretroNetplayPreferences preferences, {
    bool syncNative = true,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefNickname,
      preferences.nickname.trim().isEmpty ? 'RewindBox' : preferences.nickname.trim(),
    );
    await prefs.setBool(_prefPublicRoom, preferences.publicRoom);
    await prefs.setBool(_prefUseRelay, preferences.useRelay);
    await prefs.setString(_prefRelayServer, preferences.relayServer.handle);
    await prefs.setString(_prefCustomRelay, preferences.customRelayAddress.trim());
    await prefs.setInt(_prefMaxPlayers, preferences.maxPlayers.clamp(2, 4));
    await prefs.setInt(
      _prefInputLatency,
      preferences.inputLatencyFrames.clamp(0, 6),
    );
    await prefs.setBool(_prefHideButton, preferences.hideInGameButton);
    if (syncNative) {
      await LibretroInternalBridge.netplaySetButtonHidden(
        preferences.hideInGameButton,
      );
    }
  }

  static Future<bool> loadButtonHidden() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_prefHideButton) ?? false;
  }

  static Future<void> saveButtonHidden(bool hidden, {bool syncNative = true}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefHideButton, hidden);
    if (syncNative) {
      await LibretroInternalBridge.netplaySetButtonHidden(hidden);
    }
  }
}

/// Lightweight HTTP status exception avoiding `dart:io` clashes in web/test builds.
class HttpException implements Exception {
  const HttpException(this.message);
  final String message;

  @override
  String toString() => 'HttpException: $message';
}
