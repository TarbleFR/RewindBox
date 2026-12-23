#!/usr/bin/env python3
"""Host contract tests for unified catalogue pin tracking and auto-sync."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import unittest

try:
    import yaml  # type: ignore
except ModuleNotFoundError:
    yaml = None

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/catalogues'))
import auto_sync  # noqa: E402
import watch  # noqa: E402


class CataloguesAutoSyncTests(unittest.TestCase):
    def test_watch_covers_all_unified_catalogues(self) -> None:
        all_pins = watch.pins()
        categories = {pin['catalogue'] for pin in all_pins}
        for expected in ('enhancements', 'textures', 'cheats', 'shaders', 'skins', 's2arm_pso'):
            self.assertIn(expected, categories, f'missing catalogue pins for {expected}')

    def test_replace_pin_shas_only_updates_exact_40_hex_matches(self) -> None:
        a = 'a' * 40
        b = 'b' * 40
        c = 'c' * 40
        sample = f"revision: '{a}', origin: 'https://example/{a}/', other: '{c}'"
        out = auto_sync._replace_pin_shas(sample, {a: b})
        self.assertEqual(out, f"revision: '{b}', origin: 'https://example/{b}/', other: '{c}'")

    def test_run_sync_dry_run_separates_syncable_review_and_engine_pins(self) -> None:
        fake_rows = [
            {'catalogue': 'skins', 'id': 'pocketarch', 'kind': 'git', 'pinned': '1' * 40, 'head': '2' * 40, 'state': 'moved', 'url': 'https://example/p'},
            {'catalogue': 's2arm_pso', 'id': 'nxnative', 'kind': 'git', 'pinned': '3' * 40, 'head': '3' * 40, 'state': 'current', 'url': 'https://example/n'},
            {'catalogue': 'cheats', 'id': 'libretro', 'kind': 'git', 'pinned': '4' * 40, 'head': '5' * 40, 'state': 'moved', 'url': 'https://example/c'},
            {'catalogue': 'shaders', 'id': 'slang', 'kind': 'git', 'pinned': '6' * 40, 'head': '7' * 40, 'state': 'moved', 'url': 'https://example/s'},
            {'catalogue': 'enhancements', 'id': 'dolphin-gamesettings', 'kind': 'engine', 'pinned': '8' * 40, 'head': '9' * 40, 'state': 'engine', 'url': 'https://example/d'},
        ]
        summary = auto_sync.run_sync(dry_run=True, pin_rows=fake_rows)
        cats = summary['catalogues']
        self.assertEqual(cats['skins']['status'], 'would_update')
        self.assertEqual(cats['s2arm_pso']['status'], 'current')
        self.assertEqual(cats['enhancements']['status'], 'current')
        self.assertEqual(cats['cheats']['status'], 'upstream_moved_needs_review')
        self.assertEqual(cats['shaders']['status'], 'upstream_moved_needs_review')

    def test_auto_sync_workflow_schedule_and_official_guard(self) -> None:
        workflow_path = ROOT / '.github/workflows/catalogues-auto-sync.yml'
        self.assertTrue(workflow_path.exists())
        text = workflow_path.read_text(encoding='utf-8')
        if yaml is not None:
            data = yaml.safe_load(text)
            triggers = data.get('on') or data.get(True)
            self.assertIn('schedule', triggers)
            self.assertIn('workflow_dispatch', triggers)
        else:
            self.assertIn('schedule:', text)
            self.assertIn('cron:', text)
            self.assertIn('workflow_dispatch:', text)
        self.assertIn('[skip ci]', text)

        guard_spec = importlib.util.spec_from_file_location(
            'check_official_guard', ROOT / '.github/ipa-protection/check_official_guard.py'
        )
        guard_mod = importlib.util.module_from_spec(guard_spec)
        assert guard_spec and guard_spec.loader
        guard_spec.loader.exec_module(guard_mod)
        for job_id, lines in guard_mod.jobs(text):
            cond = next((l for l in lines if l.startswith('    if: ')), '')
            self.assertTrue(guard_mod.guarded(cond), f'job {job_id} must guard TarbleFR/RewindBox')

    def test_catalogue_update_locale_covers_all_12_languages(self) -> None:
        text = (ROOT / 'lib/l10n/catalogue_update_locale.dart').read_text(encoding='utf-8')
        for loc in ('en', 'fr', 'de', 'es', 'it', 'pt', 'ru', 'id', 'ja', 'ko', 'zh', 'zh_Hant'):
            self.assertIn(f"'{loc}':", text)


if __name__ == '__main__':
    unittest.main()
