import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/l10n/libretro_locale.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/screens/libretro/libretro_netplay_screen.dart';
import 'package:neostation/services/libretro_core_catalog.dart';
import 'package:neostation/services/libretro_internal_service.dart';
import 'package:neostation/services/libretro_netplay_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const SystemModel _snes = SystemModel(
  id: 'snes',
  folderName: 'snes',
  realName: 'Super Nintendo',
  iconImage: 'assets/images/systems/snes-icon.webp',
  color: '#6C63FF',
  folders: <String>['snes', 'sfc'],
  extensions: <String>['sfc', 'smc'],
);

const GameModel _marioKart = GameModel(
  romname: 'Super Mario Kart (USA).sfc',
  realname: 'Super Mario Kart',
  name: 'Super Mario Kart',
  year: '1992',
  developer: 'Nintendo',
  publisher: 'Nintendo',
  genre: 'Racing',
  players: '2',
  rating: 4.8,
  romPath: '/roms/snes/Super Mario Kart (USA).sfc',
);

const GameModel _bomberman = GameModel(
  romname: 'Super Bomberman (Europe).sfc',
  realname: 'Super Bomberman',
  name: 'Super Bomberman',
  year: '1993',
  developer: 'Hudson Soft',
  publisher: 'Hudson Soft',
  genre: 'Action',
  players: '4',
  rating: 4.5,
  romPath: '/roms/snes/Super Bomberman (Europe).sfc',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('LibretroNetplayService core & lobby support', () {
    test('resolves all 35 bundled Libretro cores and common RetroArch lobby aliases', () {
      expect(LibretroCoreCatalog.cores.length, greaterThanOrEqualTo(35));
      for (final core in LibretroCoreCatalog.cores.values) {
        expect(
          LibretroNetplayService.resolveCoreId(core.id),
          core.id,
          reason: 'core id ${core.id}',
        );
        expect(
          LibretroNetplayService.resolveCoreId(core.displayName),
          core.id,
          reason: 'displayName ${core.displayName}',
        );
      }
      expect(LibretroNetplayService.resolveCoreId('Nestopia UE'), 'nestopia');
      expect(LibretroNetplayService.resolveCoreId('FinalBurn Neo'), 'fbneo');
      expect(LibretroNetplayService.resolveCoreId('Mednafen PSX HW'), 'mednafen_psx_hw');
      expect(LibretroNetplayService.resolveCoreId('Citra'), 'azahar');
      expect(LibretroNetplayService.resolveCoreId('Beetle Cygne'), 'mednafen_wswan');
      expect(LibretroNetplayService.resolveCoreId('UnknownCoreXYZ'), isNull);
    });

    test('parses RetroArch lobby JSON rooms (direct & MITM relay) and matches local ROMs', () async {
      final client = MockClient((request) async {
        expect(request.headers['User-Agent'], 'RetroArch');
        final body = jsonEncode([
          {
            'fields': {
              'id': 101,
              'username': 'ToadPlayer',
              'country': 'FR',
              'game_name': 'Super Mario Kart (USA) [!]',
              'game_crc': 'CD80DB86',
              'core_name': 'Snes9x',
              'core_version': '1.62.3',
              'ip': '203.0.113.10',
              'port': 55435,
              'mitm_ip': 'europe-west1.relay.retroarch.com',
              'mitm_port': 55435,
              'mitm_session': 'ABCDEFGHIJKLMNOP',
              'has_password': false,
              'has_spectate_password': false,
              'connectable': true,
              'player_count': 1,
              'spectator_count': 0,
            },
          },
          {
            'fields': {
              'id': 102,
              'username': 'ArcadeFan',
              'game_name': 'Metal Slug',
              'core_name': 'FinalBurn Neo',
              'core_version': '1.0.0',
              'ip': '198.51.100.4',
              'port': 55435,
              'has_password': true,
            },
          },
        ]);
        return http.Response(body, 200);
      });

      final rooms = await LibretroNetplayService.fetchPublicRooms(client: client);
      expect(rooms, hasLength(2));

      final snesRoom = rooms[0];
      expect(snesRoom.usesRelay, isTrue);
      expect(snesRoom.effectiveHost, 'europe-west1.relay.retroarch.com');
      expect(snesRoom.effectivePort, 55435);
      expect(snesRoom.matchedCoreId, 'snes9x');
      expect(LibretroNetplayService.roomMatchesSystem(snesRoom, 'snes'), isTrue);
      expect(LibretroNetplayService.roomMatchesSystem(snesRoom, 'nes'), isFalse);
      expect(
        LibretroNetplayService.matchGameForRoom(snesRoom, [_marioKart, _bomberman]),
        _marioKart,
      );

      final arcadeRoom = rooms[1];
      expect(arcadeRoom.usesRelay, isFalse);
      expect(arcadeRoom.hasPassword, isTrue);
      expect(arcadeRoom.matchedCoreId, 'fbneo');
    });

    test('RBN1 invite code encodes, decodes and parses join targets', () {
      const invite = LibretroNetplayInvite(
        host: 'europe-west1.relay.retroarch.com',
        port: 55435,
        mitmSession: '0123456789ABCDEF',
        coreId: 'snes9x',
        coreName: 'Snes9x',
        gameName: 'Super Mario Kart',
        contentCrc: 'CD80DB86',
        hasPassword: true,
      );
      final encoded = invite.encode();
      expect(encoded, startsWith('RBN1:'));

      final decoded = LibretroNetplayInvite.tryDecode(encoded);
      expect(decoded, isNotNull);
      expect(decoded!.host, invite.host);
      expect(decoded.port, 55435);
      expect(decoded.mitmSession, '0123456789ABCDEF');
      expect(decoded.coreId, 'snes9x');
      expect(decoded.gameName, 'Super Mario Kart');
      expect(decoded.hasPassword, isTrue);

      final parsedDirect = LibretroNetplayService.parseJoinTarget('192.168.1.42:55440');
      expect(parsedDirect, isNotNull);
      expect(parsedDirect!.host, '192.168.1.42');
      expect(parsedDirect.port, 55440);
      expect(parsedDirect.mitmSession, isEmpty);

      final parsedDefault = LibretroNetplayService.parseJoinTarget('10.0.0.5');
      expect(parsedDefault!.port, LibretroNetplayService.defaultPort);
    });

    test('persists preferences and in-game HUD button visibility', () async {
      const custom = LibretroNetplayPreferences(
        nickname: 'Tarble',
        publicRoom: false,
        useRelay: true,
        relayServer: LibretroNetplayRelayServer.nyc,
        maxPlayers: 4,
        inputLatencyFrames: 2,
        hideInGameButton: true,
      );
      await LibretroNetplayService.savePreferences(custom, syncNative: false);
      final reloaded = await LibretroNetplayService.loadPreferences(syncNative: false);
      expect(reloaded.nickname, 'Tarble');
      expect(reloaded.publicRoom, isFalse);
      expect(reloaded.relayServer, LibretroNetplayRelayServer.nyc);
      expect(reloaded.maxPlayers, 4);
      expect(reloaded.inputLatencyFrames, 2);
      expect(reloaded.hideInGameButton, isTrue);
    });
  });

  group('LibretroNetplayScreen UI workflows', () {
    final en = LibretroLocale.values['en']!;

    testWidgets('lists LAN + lobby rooms, hosts a room, joins by code, and toggles HUD button',
        (tester) async {
      final launches = <({GameModel game, LibretroNetplayLaunchConfig config})>[];

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          home: LibretroNetplayScreen(
            system: _snes,
            games: const <GameModel>[_marioKart, _bomberman],
            initialGame: _marioKart,
            fetchPublicRooms: () async => const <LibretroNetplayRoom>[
              LibretroNetplayRoom(
                username: 'LuigiHost',
                gameName: 'Super Mario Kart (USA)',
                coreName: 'Snes9x',
                coreVersion: '1.62.3',
                ip: '203.0.113.5',
                port: 55435,
                mitmIp: 'europe-west1.relay.retroarch.com',
                mitmPort: 55435,
                mitmSession: 'ABCDEFGHIJKLMNOP',
              ),
            ],
            discoverLanRooms: () async => const <LibretroNetplayRoom>[
              LibretroNetplayRoom(
                username: 'LivingRoom',
                gameName: 'Super Bomberman',
                coreName: 'Snes9x',
                coreVersion: '1.62.3',
                ip: '192.168.1.99',
                port: 55435,
                isLan: true,
              ),
            ],
            launchGame: ({
              required SystemModel system,
              required GameModel game,
              required Locale locale,
              required LibretroNetplayLaunchConfig netplay,
            }) async {
              launches.add((game: game, config: netplay));
              return const LibretroLaunchOutcome(success: true);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Both LAN and Lobby rooms render with matched-library badges.
      expect(find.text('Super Bomberman'), findsOneWidget);
      expect(find.text('Super Mario Kart (USA)'), findsOneWidget);
      expect(find.text(en['netplayGameMatched']!), findsNWidgets(2));

      // Toggle "Hide multiplayer button in game".
      await tester.tap(find.byKey(const ValueKey('netplay-hide-hud-switch')));
      await tester.pumpAndSettle();
      expect(await LibretroNetplayService.loadButtonHidden(), isTrue);

      // Join the LAN room directly as player.
      await tester.tap(find.text(en['netplayJoinAsPlayer']!).first);
      await tester.pumpAndSettle();
      expect(launches, hasLength(1));
      expect(launches.first.game, _bomberman);
      expect(launches.first.config.role, LibretroNetplayRole.client);
      expect(launches.first.config.hostAddress, '192.168.1.99');

      // Switch to Create Room tab and launch hosted room.
      await tester.tap(find.byKey(const ValueKey('netplay-tab-host')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('netplay-launch-host-button')));
      await tester.tap(find.byKey(const ValueKey('netplay-launch-host-button')));
      await tester.pumpAndSettle();
      expect(launches, hasLength(2));
      expect(launches[1].game, _marioKart);
      expect(launches[1].config.role, LibretroNetplayRole.host);
      expect(launches[1].config.useRelay, isTrue);

      // Switch to Join tab and join via RBN1 invite code.
      await tester.tap(find.byKey(const ValueKey('netplay-tab-join')));
      await tester.pumpAndSettle();
      const invite = LibretroNetplayInvite(
        host: 'us-east1.relay.retroarch.com',
        port: 55435,
        mitmSession: 'ZYXWVUTSRQPONMLK',
        coreId: 'snes9x',
        gameName: 'Super Mario Kart',
      );
      await tester.enterText(
        find.byKey(const ValueKey('netplay-join-target-field')),
        invite.encode(),
      );
      await tester.ensureVisible(find.byKey(const ValueKey('netplay-launch-join-button')));
      await tester.tap(find.byKey(const ValueKey('netplay-launch-join-button')));
      await tester.pumpAndSettle();
      expect(launches, hasLength(3));
      expect(launches[2].config.role, LibretroNetplayRole.client);
      expect(launches[2].config.hostAddress, 'us-east1.relay.retroarch.com');
      expect(launches[2].config.mitmSession, 'ZYXWVUTSRQPONMLK');
    });
  });
}
