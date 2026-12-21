#!/usr/bin/env python3
"""Host contract tests for RewindBox's enriched skin and overlay catalogues."""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parents[1]
OVERLAYS_JSON = ROOT / 'assets/data/libretro_skin_overlays.json'
COMMUNITY_JSON = ROOT / 'assets/data/community_controller_skins.json'
CONVERTER_DART = ROOT / 'lib/services/libretro_overlay_converter.dart'
CORE_CATALOG_DART = ROOT / 'lib/services/libretro_core_catalog.dart'
SKIN_CATALOGS_DART = ROOT / 'lib/services/libretro_skin_catalogs.dart'
NATIVE_SKIN_M = ROOT / 'packages/libretro_internal_bridge/ios/Classes/LibretroSkin.m'

HEX40 = re.compile(r'^[0-9a-f]{40}$')


def _parse_converter_game_types() -> dict[str, str]:
    text = CONVERTER_DART.read_text(encoding='utf-8')
    match = re.search(r'static const Map<String, String> gameTypes = <String, String>\{(.*?)\};', text, re.S)
    assert match, 'gameTypes map not found in libretro_overlay_converter.dart'
    return dict(re.findall(r"'([^']+)'\s*:\s*'([^']+)'", match.group(1)))


def _parse_native_consoles_for_game_type() -> set[str]:
    text = NATIVE_SKIN_M.read_text(encoding='utf-8')
    match = re.search(r'^\+\s*\(NSArray<NSString \*>\s*\*\)consolesForGameTypeIdentifier:(.*?)^\}', text, re.S | re.M)
    assert match, 'consolesForGameTypeIdentifier definition not found in LibretroSkin.m'
    return set(re.findall(r'@"([^"]+)"', match.group(1)))


class SkinCatalogEnrichmentTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.overlays = json.loads(OVERLAYS_JSON.read_text(encoding='utf-8'))
        cls.community = json.loads(COMMUNITY_JSON.read_text(encoding='utf-8'))
        cls.game_types = _parse_converter_game_types()
        cls.native_tokens = _parse_native_consoles_for_game_type()

    def test_overlay_catalog_sources_pins_notices_and_coverage(self) -> None:
        sources = self.overlays.get('sources') or {}
        entries = self.overlays.get('entries') or []
        self.assertGreaterEqual(len(sources), 6)
        self.assertGreaterEqual(len(entries), 350)
        for src_id, meta in sources.items():
            self.assertRegex(meta.get('commit', ''), HEX40, src_id)
            self.assertTrue(meta.get('repository'), src_id)
            self.assertTrue(meta.get('license'), src_id)
            self.assertTrue(meta.get('license_uri'), src_id)
        seen_ids: set[str] = set()
        seen_paths: set[tuple[str, str]] = set()
        candidate_consoles: set[str] = set()
        for entry in entries:
            self.assertIn(entry['source'], sources, entry.get('id'))
            self.assertNotIn(entry['id'], seen_ids, entry.get('id'))
            seen_ids.add(entry['id'])
            key = (entry['source'], entry['path'])
            self.assertNotIn(key, seen_paths, key)
            seen_paths.add(key)
            self.assertTrue(entry['path'].endswith('.cfg'), entry['path'])
            self.assertTrue(entry.get('notice_files'), f"missing notice_files for {entry['path']}")
            if 'excluded' not in entry:
                self.assertTrue(entry.get('consoles'), entry['path'])
                for console in entry['consoles']:
                    if console == '3ds':
                        self.assertEqual(entry['id'], 'li-3668b365a340', 'only the preserved 3DS reference entry may list 3ds')
                        continue
                    self.assertIn(console, self.game_types, f'unmapped overlay console {console} in {entry["path"]}')
                    candidate_consoles.add(console)
        self.assertGreaterEqual(len(candidate_consoles), 38, 'overlays should cover nearly all Libretro consoles')

    def test_converter_game_types_map_cleanly_to_native_and_keep_3ds_excluded(self) -> None:
        self.assertNotIn('3ds', self.game_types, '3ds must remain excluded from RetroArch overlay converter')
        for console, gti in self.game_types.items():
            suffix = gti.rsplit('.', 1)[-1].lower()
            self.assertIn(suffix, self.native_tokens, f'{console} -> {gti} suffix {suffix!r} missing from LibretroSkin.m')

    def test_community_skins_catalog_schema_links_and_deduplication(self) -> None:
        raw_bytes = COMMUNITY_JSON.read_bytes()
        self.assertLess(len(raw_bytes), 8 * 1024 * 1024, 'community_controller_skins.json must stay under 8 MiB OTA cap')
        self.assertEqual(self.community.get('version'), 1)
        skins = self.community.get('skins') or []
        self.assertGreaterEqual(len(skins), 3000)

        dart_sources_text = SKIN_CATALOGS_DART.read_text(encoding='utf-8')
        allowed_sources = set(re.findall(r"static const String \w+ = '([^']+)';", dart_sources_text))
        allowed_consoles = set(self.game_types.keys()) | {'3ds', 'gc', 'wii', 'ps2', 'switch'}

        seen_ids: set[str] = set()
        seen_keys: set[tuple[str, str]] = set()
        covered_consoles: set[str] = set()
        for skin in skins:
            sid = skin.get('id')
            name = skin.get('name')
            url = skin.get('downloadURL')
            source = skin.get('source')
            systems = skin.get('systems') or []
            archive_entry = skin.get('archiveEntry') or ''
            self.assertTrue(isinstance(sid, str) and sid, skin)
            self.assertTrue(isinstance(name, str) and name, sid)
            self.assertTrue(isinstance(url, str) and url.startswith('https://'), sid)
            parsed = urlparse(url)
            self.assertTrue(parsed.netloc, url)
            lower_path = parsed.path.lower()
            self.assertTrue(
                lower_path.endswith(('.deltaskin', '.manicskin', '.zip')),
                f'non-direct download URL for {sid}: {url}',
            )
            self.assertIn(source, allowed_sources, f'unknown source {source} in {sid}')
            self.assertTrue(systems, f'no systems for {sid}')
            for console in systems:
                self.assertIn(console, allowed_consoles, f'unsupported console {console} in {sid}')
                covered_consoles.add(console)
            if archive_entry:
                self.assertTrue(
                    archive_entry.lower().endswith(('.deltaskin', '.manicskin')),
                    f'invalid archiveEntry {archive_entry} in {sid}',
                )
            self.assertNotIn(sid, seen_ids, f'duplicate id {sid}')
            seen_ids.add(sid)
            # Match Dart's normalizeDownloadURL: host is case-insensitive, path is case-sensitive.
            dedup_key = (f'{parsed.netloc.lower()}{parsed.path}', archive_entry)
            self.assertNotIn(dedup_key, seen_keys, f'duplicate download key {dedup_key}')
            seen_keys.add(dedup_key)

        for core_console in ('gba', 'gb', 'gbc', 'nes', 'snes', 'nds', '3ds', 'n64', 'md', 'arcade', 'gc', 'pce', 'ws', 'vb'):
            self.assertIn(core_console, covered_consoles, f'missing community skins for {core_console}')


if __name__ == '__main__':
    unittest.main()
