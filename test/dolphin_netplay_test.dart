import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/dolphin_netplay_locale.dart';
import 'package:neostation/services/dolphin_netplay_service.dart';

void main() {
  group('DolphinNetPlayService', () {
    const sessions = [
      DolphinNetPlaySessionEntry(
        name: 'Mario Kart Wii EU',
        region: 'EU',
        method: 'traversal',
        serverId: 'abcd1234',
        gameId: 'Mario Kart Wii (RMCP01)',
        version: '2409-123',
        playerCount: 3,
        port: 2626,
        hasPassword: false,
        inGame: false,
        versionCompatible: true,
      ),
      DolphinNetPlaySessionEntry(
        name: 'Melee Ranked',
        region: 'NA',
        method: 'traversal',
        serverId: 'zzzz9999',
        gameId: 'Super Smash Bros. Melee (GALE01)',
        version: '2407-001',
        playerCount: 2,
        port: 2626,
        hasPassword: true,
        inGame: true,
        versionCompatible: false,
      ),
    ];

    test('filters live sessions by query, region, inGame, compatibility and password', () {
      expect(
        DolphinNetPlayService.filterSessions(sessions, query: 'mario').length,
        1,
      );
      expect(
        DolphinNetPlayService.filterSessions(sessions, region: 'NA').single.name,
        'Melee Ranked',
      );
      expect(
        DolphinNetPlayService.filterSessions(sessions, hideInGame: true).single.name,
        'Mario Kart Wii EU',
      );
      expect(
        DolphinNetPlayService.filterSessions(sessions, hideIncompatible: true).single.name,
        'Mario Kart Wii EU',
      );
      expect(
        DolphinNetPlayService.filterSessions(sessions, hidePassword: true).single.name,
        'Mario Kart Wii EU',
      );
    });

    test('validates join input for traversal and direct connections', () {
      expect(
        DolphinNetPlayService.validateJoin(
          useTraversal: true,
          address: '   ',
          port: 2626,
        ),
        'missingAddress',
      );
      expect(
        DolphinNetPlayService.validateJoin(
          useTraversal: true,
          address: 'a1b2c3d4',
          port: 0,
        ),
        isNull,
      );
      expect(
        DolphinNetPlayService.validateJoin(
          useTraversal: false,
          address: '192.168.1.25',
          port: 70000,
        ),
        'invalidPort',
      );
      expect(
        DolphinNetPlayService.validateJoin(
          useTraversal: false,
          address: '192.168.1.25',
          port: 2626,
        ),
        isNull,
      );
    });

    test('parses full room state payload cleanly', () {
      final state = DolphinNetPlayState.fromMap({
        'active': true,
        'connected': true,
        'hosting': true,
        'inGame': false,
        'useTraversal': true,
        'traversalState': 'connected',
        'hostCode': 'deadbeef',
        'listenPort': 2626,
        'selectedGameName': 'Mario Kart Wii (RMCP01)',
        'selectedGameSystem': 'wii',
        'selectedGameStatus': 'sameGame',
        'padBuffer': 6,
        'players': [
          {
            'pid': 1,
            'name': 'Host',
            'ping': 12,
            'gameStatus': 'sameGame',
            'isHost': true,
            'isLocal': true,
            'mapping': '[1---]',
          },
        ],
        'padMapping': [1, 2, 0, 0],
        'wiimoteMapping': [1, 0, 0, 0],
        'chat': [
          {'id': 1, 'timestampMs': 1000, 'kind': 'system', 'text': 'Host joined.'},
        ],
      });
      expect(state.active, isTrue);
      expect(state.hostCode, 'deadbeef');
      expect(state.padBuffer, 6);
      expect(state.players.single.isHost, isTrue);
      expect(state.padMapping, [1, 2, 0, 0]);
      expect(state.chat.single.text, 'Host joined.');
    });
  });

  group('DolphinNetPlayLocale', () {
    test('provides prefixed labels and covers all 12 app locales', () {
      for (final code in ['en', 'fr', 'es', 'de', 'it', 'pt', 'ja', 'ko', 'zh', 'zh_Hant', 'ru', 'nl', 'ar']) {
        final labels = DolphinNetPlayLocale.prefixedLabels(code);
        expect(labels['netplay.title'], isNotEmpty);
        expect(labels['netplay.hudButtonToggle'], isNotEmpty);
        expect(labels['netplay.tabBrowse'], isNotEmpty);
      }
      expect(DolphinNetPlayLocale.localeKey(const Locale('fr', 'FR')), 'fr');
      expect(DolphinNetPlayLocale.localeKey(const Locale('zh', 'TW')), 'zh_Hant');
    });
  });
}
