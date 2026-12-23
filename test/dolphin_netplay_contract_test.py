#!/usr/bin/env python3
"""Contract checks for Dolphin Netplay core exports, iOS HUD/menu controls and Flutter entry points."""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

REQUIRED_EXPORTS = (
    'neostation_dolphin_netplay_abi',
    'neostation_dolphin_netplay_version',
    'neostation_dolphin_netplay_set_library_roots',
    'neostation_dolphin_netplay_list_local_games',
    'neostation_dolphin_netplay_index_list',
    'neostation_dolphin_netplay_decrypt_session_id',
    'neostation_dolphin_netplay_host',
    'neostation_dolphin_netplay_join',
    'neostation_dolphin_netplay_state',
    'neostation_dolphin_netplay_command',
    'neostation_dolphin_netplay_commit_boot',
    'neostation_dolphin_netplay_leave',
)


def load_patcher():
    spec = importlib.util.spec_from_file_location(
        'patch_dolphin_internal_core_v2',
        ROOT / 'build-utils/patch_dolphin_internal_core_v2.py',
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class DolphinNetPlayCoreContract(unittest.TestCase):
    def test_core_bridge_includes_all_netplay_exports_and_guards(self):
        patcher = load_patcher()
        src = patcher.BRIDGE_SOURCE
        for symbol in REQUIRED_EXPORTS:
            self.assertIn(f'{symbol}(', src, f'Missing Netplay C export: {symbol}')
        # Lockstep safety: ShutdownRuntime must wake GetNetPads before Core::Shutdown.
        self.assertIn('DOLNetPlayBeforeCoreStop();', src)
        # Never freeze lockstep emulation when pausing while NetPlay is active.
        self.assertIn('if (paused && NetPlay::IsNetPlayRunning()) return 1;', src)
        # Savestates stay blocked during NetPlay.
        self.assertIn('!NetPlay::IsNetPlayRunning()', src)
        # Solo game must stop cleanly before NetPlay_Enable() in OnMsgStartGame().
        self.assertIn('if (g_running.load() && !NetPlay::IsNetPlayRunning())', src)
        # Upstream client destroyed before server (MainWindow::NetPlayQuit order).
        c_pos = src.index('g_netplay_client.reset();')
        s_pos = src.index('g_netplay_server.reset();')
        self.assertLess(c_pos, s_pos)

    def test_producer_workflow_and_component_require_netplay_exports(self):
        wf = (ROOT / '.github/workflows/achievement-translation-dolphin.yml').read_text(encoding='utf-8')
        comp = (ROOT / '.github/diagnostics/dolphin_core_component.py').read_text(encoding='utf-8')
        self.assertIn("'netplay_abi': 1", wf)
        for symbol in REQUIRED_EXPORTS:
            self.assertIn(f'_{symbol}', wf)
            self.assertIn(f'_{symbol}', comp)


class DolphinNetPlayBridgeAndUIContract(unittest.TestCase):
    def test_ios_hud_button_placement_and_hide_toggle_wiring(self):
        plugin = (ROOT / 'packages/dolphin_internal_bridge/ios/Classes/DolphinInternalBridgePlugin.mm').read_text(encoding='utf-8')
        menu_mm = (ROOT / 'packages/dolphin_internal_bridge/ios/Classes/DolphinSessionMenu.mm').read_text(encoding='utf-8')
        menu_h = (ROOT / 'packages/dolphin_internal_bridge/ios/Classes/DolphinSessionMenu.h').read_text(encoding='utf-8')
        prefs = (ROOT / 'packages/dolphin_internal_bridge/ios/Classes/DOLNetPlayPreferences.h').read_text(encoding='utf-8')
        icon = (ROOT / 'packages/dolphin_internal_bridge/ios/Classes/DOLNetPlayIcon.h').read_text(encoding='utf-8')
        sheet = (ROOT / 'packages/dolphin_internal_bridge/ios/Classes/DolphinNetPlaySheet.mm').read_text(encoding='utf-8')

        # Multiplayer button sits immediately beside the in-game menu button while keeping chrome test compatibility.
        self.assertIn('[netplay.leadingAnchor constraintEqualToAnchor:close.trailingAnchor constant:8.0]', plugin)
        self.assertIn('[performance.leadingAnchor constraintEqualToAnchor:close.trailingAnchor constant:8.0]', plugin)
        self.assertIn('DOLNetPlayButtonHiddenKey', prefs)
        self.assertIn('DOLNetPlayIconImage(', icon)
        self.assertIn('DOLMenuNetPlay', menu_mm)
        self.assertIn('openNetPlay', menu_h)
        self.assertIn('setNetPlayButtonHidden', menu_h)
        self.assertIn('dolphin.menu.toggleNetPlayButton', menu_mm)
        self.assertIn('dolphin.hud.netplay', plugin)
        # In-game sheet supports browsing public sessions, joining, hosting, inviting & hiding button.
        for needle in ('refreshPublicSessions', 'performHostRoom', 'performJoinAddress', 'presentPadMappingPicker', 'toggleButtonHidden'):
            self.assertIn(needle, sheet)

    def test_flutter_playlist_and_12_locales_wiring(self):
        playlist = (ROOT / 'lib/widgets/dolphin_internal_playlist_actions.dart').read_text(encoding='utf-8')
        import_loc = (ROOT / 'lib/l10n/dolphin_import_locale.dart').read_text(encoding='utf-8')
        np_loc = (ROOT / 'lib/l10n/dolphin_netplay_locale.dart').read_text(encoding='utf-8')
        v2 = (ROOT / 'lib/services/dolphin_internal_v2_service.dart').read_text(encoding='utf-8')

        self.assertIn("value: 'netplay'", playlist)
        self.assertIn('DolphinNetPlayIcon', playlist)
        self.assertIn('DolphinNetPlaySheet.open', playlist)
        self.assertIn('DolphinNetPlayLocale.prefixedLabels', import_loc)
        self.assertIn('launchNetPlay', v2)
        for code in ('en', 'fr', 'es', 'de', 'it', 'pt', 'ja', 'ko', 'zh', 'zh_Hant', 'ru', 'nl', 'ar'):
            self.assertIn(f"'{code}':", np_loc)


if __name__ == '__main__':
    unittest.main()
