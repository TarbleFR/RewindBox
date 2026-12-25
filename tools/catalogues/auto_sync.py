#!/usr/bin/env python3
"""Safely detect upstream catalogue updates and rebuild RewindBox's unified catalogues.

Uses tools/catalogues/watch.py to inspect pinned upstream sources:
  - skins      tools/build_skin_overlay_catalog.py -> assets/data/libretro_skin_overlays.json
  - textures   ps2ktxpak / PCSX2 GameIndex three-way merge -> native & bundled texture manifests
  - enhancements non-engine git sources -> build_enhancement_catalog.py + data verification
  - s2arm_pso  seedds/nxnative -> build-utils/s2arm/sync_nxnative_pso_catalog.py --verify

Cheats and shaders are reported when upstream moves, without bypassing their
dedicated integrity / Metal-render validation gates. Every failed build rolls
back its working-tree edits cleanly.
"""
from __future__ import annotations

import argparse
import ast
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import watch  # noqa: E402

SYNCABLE = ('skins', 'textures', 'enhancements', 's2arm_pso')
ALL_REPORTED = (*SYNCABLE, 'community_skins', 'cheats', 'shaders')
HEX40 = re.compile(r'^[0-9a-f]{40}$')


def _git_checkout_restore(rel_paths: list[str]) -> None:
    if not rel_paths:
        return
    subprocess.run(['git', 'checkout', '--', *rel_paths], cwd=ROOT, check=False)


def _replace_pin_shas(text: str, replacements: dict[str, str]) -> str:
    updated = text
    for old_sha, new_sha in replacements.items():
        if not (HEX40.match(old_sha) and HEX40.match(new_sha)) or old_sha == new_sha:
            continue
        pattern = re.compile(rf'(?<![0-9a-f]){re.escape(old_sha)}(?![0-9a-f])')
        updated = pattern.sub(new_sha, updated)
    return updated


def check_pins(
    only: set[str] | None = None,
    *,
    max_age: float = 0.0,
    pace: float = 0.25,
    cache_path: Path | None = None,
    asker: watch.Asker | None = None,
    pin_list: list[dict] | None = None,
) -> list[dict]:
    """Query upstream state for every pin (or a filtered subset)."""
    asker = asker or watch.Asker(cache_path or (ROOT / 'build/catalogue-watch/auto-sync-cache.json'), max_age, pace, False)
    rows = []
    for pin in (pin_list if pin_list is not None else watch.pins()):
        if only and pin['catalogue'] not in only:
            continue
        row = dict(pin)
        if pin['kind'] == 'http':
            answer = asker.http_state(pin['url'])
            row['state'] = answer.get('state') or (
                'moved' if answer.get('changed') else 'current' if answer.get('changed') is False else 'unchecked'
            )
        else:
            answer = asker.git_head(pin['url'])
            row['head'] = answer.get('head')
            if answer.get('head'):
                row['state'] = 'current' if answer['head'] == pin['pinned'] else (
                    'engine' if pin['kind'] == 'engine' else 'moved'
                )
            else:
                row['state'] = answer.get('state', 'unreachable')
        if answer.get('error'):
            row['error'] = answer['error']
        rows.append(row)
    return rows


def _clone_at(url: str, commit: str, dest: Path, *, full_history: bool = False) -> None:
    cmd = ['git', 'clone', '-q', '--filter=blob:none', '--no-checkout']
    if not full_history:
        cmd += ['--single-branch']
    cmd += [url, str(dest)]
    subprocess.run(cmd, check=True, env={**os.environ, 'GIT_TERMINAL_PROMPT': '0'})
    subprocess.run(['git', '-C', str(dest), 'checkout', '-q', commit], check=True)


def _sync_skins(all_rows: list[dict], moved_rows: list[dict]) -> dict:
    builder = ROOT / 'tools/build_skin_overlay_catalog.py'
    output = ROOT / 'assets/data/libretro_skin_overlays.json'
    touched = ['tools/build_skin_overlay_catalog.py', 'assets/data/libretro_skin_overlays.json']
    # Never advance libretro-overlays (42c21b99) or pocketarch (33dc23be) in-place;
    # keep all 258 original entries verbatim and update only additive overlay sources.
    additive_moved = [row for row in moved_rows if row['id'] not in ('libretro-overlays', 'pocketarch') and row.get('head')]
    if not additive_moved:
        return {'status': 'current', 'pins': len([r for r in all_rows if r['catalogue'] == 'skins'])}
    replacements = {row['pinned']: row['head'] for row in additive_moved}
    pins_by_id = {row['id']: row for row in all_rows if row['catalogue'] == 'skins'}
    extra_flags = (
        ('libretro-clean-outline', '--clean-outline-clone'),
        ('oshanotter-overlays', '--oshanotter-clone'),
        ('slatepad', '--slatepad-clone'),
        ('retropie-ia-overlays', '--retropie-ia-clone'),
        ('lemuroid-overlays', '--lemuroid-clone'),
        ('gtaforever-overlays', '--gtaforever-clone'),
    )
    try:
        builder.write_text(_replace_pin_shas(builder.read_text(encoding='utf-8'), replacements), encoding='utf-8')
        with tempfile.TemporaryDirectory(prefix='rb-skins-sync-') as tmp:
            tmp_path = Path(tmp)
            common_pin = pins_by_id['libretro-overlays']
            pocket_pin = pins_by_id['pocketarch']
            common_dir = tmp_path / 'common-overlays'
            pocket_dir = tmp_path / 'PocketArch'
            _clone_at(common_pin['url'], common_pin['pinned'], common_dir)
            _clone_at(pocket_pin['url'], pocket_pin['pinned'], pocket_dir)
            cmd = [sys.executable, str(builder), str(common_dir), str(pocket_dir), str(output), '--preserve-existing']
            for source_id, flag in extra_flags:
                pin = pins_by_id.get(source_id)
                if not pin:
                    continue
                dest = tmp_path / source_id
                _clone_at(pin['url'], replacements.get(pin['pinned'], pin['pinned']), dest)
                cmd += [flag, str(dest)]
            subprocess.run(cmd, cwd=ROOT, check=True)
        parsed = json.loads(output.read_text(encoding='utf-8'))
        if not isinstance(parsed, dict) or not parsed.get('entries') or not parsed.get('sources'):
            raise ValueError('Generated libretro_skin_overlays.json is invalid or empty')
        return {'status': 'updated', 'entries': len(parsed['entries']), 'moved': [r['id'] for r in additive_moved]}
    except Exception as error:
        _git_checkout_restore(touched)
        return {'status': 'failed', 'error': str(error), 'moved': [r['id'] for r in additive_moved]}


def _sync_s2arm_pso(moved_rows: list[dict]) -> dict:
    script = ROOT / 'build-utils/s2arm/sync_nxnative_pso_catalog.py'
    touched = ['assets/data/s2arm_pso_catalog_index.json', 'native/s2arm/pso_catalog']
    head = moved_rows[0].get('head') if moved_rows else None
    if not head or not HEX40.match(head):
        return {'status': 'skipped', 'reason': 'missing head commit'}
    existing_games = set((ROOT / 'native/s2arm/pso_catalog/games').glob('*'))
    try:
        subprocess.run([sys.executable, str(script), '--commit', head], cwd=ROOT, check=True)
        subprocess.run([sys.executable, str(script), '--verify'], cwd=ROOT, check=True)
        index = json.loads((ROOT / 'assets/data/s2arm_pso_catalog_index.json').read_text(encoding='utf-8'))
        return {'status': 'updated', 'commit': head, 'games': len(index.get('games') or {})}
    except Exception as error:
        for game_file in (ROOT / 'native/s2arm/pso_catalog/games').glob('*'):
            if game_file not in existing_games and game_file.is_file():
                game_file.unlink(missing_ok=True)
        _git_checkout_restore(touched)
        return {'status': 'failed', 'error': str(error), 'commit': head}


def _sync_textures(all_rows: list[dict], moved_rows: list[dict]) -> dict:
    report_path = ROOT / 'tools/textures/ps2ktxpak-report.json'
    if not report_path.exists():
        return {'status': 'skipped', 'reason': 'ps2ktxpak-report.json missing'}
    report = json.loads(report_path.read_text(encoding='utf-8'))
    by_id = {row['id']: row for row in moved_rows if row.get('head')}
    cat_commit = by_id['ps2ktxpak']['head'] if 'ps2ktxpak' in by_id else report['commit']
    gi_commit = by_id['pcsx2-gameindex']['head'] if 'pcsx2-gameindex' in by_id else report['gameindex_commit']
    touched = [
        'tools/textures/sources/ps2-ps2ktxpak.json',
        'tools/textures/ps2ktxpak-report.json',
        'native/textures/catalogue/manifest.json.gz',
        'packages/neo_texture_catalog/ios/Resources/manifest.json.gz',
    ]
    try:
        with tempfile.TemporaryDirectory(prefix='rb-tex-sync-') as tmp:
            tmp_path = Path(tmp)
            cat_dir = tmp_path / 'ps2ktxpak'
            _clone_at(report['catalog'], cat_commit, cat_dir, full_history=True)
            pcsx2_dir = tmp_path / 'pcsx2'
            subprocess.run(
                ['git', 'clone', '-q', '--filter=blob:none', '--no-checkout', '--depth', '1',
                 'https://github.com/PCSX2/pcsx2', str(pcsx2_dir)],
                check=True,
                env={**os.environ, 'GIT_TERMINAL_PROMPT': '0'},
            )
            subprocess.run(['git', '-C', str(pcsx2_dir), 'sparse-checkout', 'init', '--cone'], check=True)
            subprocess.run(['git', '-C', str(pcsx2_dir), 'sparse-checkout', 'set', 'bin/resources'], check=True)
            subprocess.run(['git', '-C', str(pcsx2_dir), 'checkout', '-q', gi_commit], check=True)
            gameindex_file = pcsx2_dir / 'bin/resources/GameIndex.yaml'
            subprocess.run(
                [sys.executable, str(ROOT / 'tools/textures/import_ps2ktxpak.py'),
                 '--catalog', str(cat_dir), '--gameindex', str(gameindex_file),
                 '--commit', cat_commit, '--gameindex-commit', gi_commit],
                cwd=ROOT,
                check=True,
            )
            subprocess.run([sys.executable, str(ROOT / 'tools/textures/build_catalogue.py')], cwd=ROOT, check=True)
            subprocess.run([sys.executable, str(ROOT / 'tools/textures/build_catalogue.py'), '--check'], cwd=ROOT, check=True)
            subprocess.run([sys.executable, str(ROOT / 'test/texture_catalogue_publication_test.py')], cwd=ROOT, check=True)
        return {'status': 'updated', 'moved': [r['id'] for r in moved_rows]}
    except Exception as error:
        _git_checkout_restore(touched)
        return {'status': 'failed', 'error': str(error), 'moved': [r['id'] for r in moved_rows]}


def _sync_enhancements(moved_rows: list[dict]) -> dict:
    builder = ROOT / 'tools/enhancements/build_enhancement_catalog.py'
    r_dir = ROOT / 'native/enhancements/catalogue/r'
    existing_revs = {p.name for p in r_dir.iterdir() if p.is_dir()} if r_dir.exists() else set()
    touched = [
        'tools/enhancements/build_enhancement_catalog.py',
        'assets/data/enhancements_index.json.gz',
        'native/enhancements/catalogue',
    ]
    sources_ast = watch.assignments(builder, {'SOURCES', 'ENGINES'})
    sources_map = sources_ast.get('SOURCES') or {}
    all_engines = tuple(sources_ast.get('ENGINES') or ('melonx', 'rpcs3', 'armsx2', 'dolphin', 'azahar'))
    sync_rows = [row for row in moved_rows if row['id'] in sources_map and row.get('head')]
    if not sync_rows:
        return {'status': 'skipped', 'reason': 'no syncable SOURCES entry moved'}
    replacements = {row['pinned']: row['head'] for row in sync_rows}
    dirty_engines = {
        eng
        for row in sync_rows
        for eng in (sources_map.get(row['id'], {}).get('engines') or [])
    }
    reuse_engines = [eng for eng in all_engines if eng not in dirty_engines]
    try:
        updated_src = _replace_pin_shas(builder.read_text(encoding='utf-8'), replacements)
        ast.parse(updated_src)
        builder.write_text(updated_src, encoding='utf-8')
        with tempfile.TemporaryDirectory(prefix='rb-enh-sync-') as tmp:
            cmd = [sys.executable, str(builder), '--cache', tmp]
            if reuse_engines:
                cmd += ['--reuse-engines', ','.join(reuse_engines)]
            subprocess.run(cmd, cwd=ROOT, check=True)
        subprocess.run([sys.executable, str(ROOT / 'test/enhancement_catalog_data_test.py')], cwd=ROOT, check=True)
        return {
            'status': 'updated',
            'moved': [r['id'] for r in sync_rows],
            'reused_engines': reuse_engines,
        }
    except Exception as error:
        if r_dir.exists():
            for child in r_dir.iterdir():
                if child.is_dir() and child.name not in existing_revs:
                    shutil.rmtree(child, ignore_errors=True)
        _git_checkout_restore(touched)
        return {'status': 'failed', 'error': str(error), 'moved': [r['id'] for r in sync_rows]}


def run_sync(
    only: set[str] | None = None,
    *,
    dry_run: bool = False,
    pin_rows: list[dict] | None = None,
) -> dict:
    """Inspect upstream pins and rebuild every moved syncable unified catalogue."""
    rows = pin_rows if pin_rows is not None else check_pins(only=only)
    by_cat: dict[str, list[dict]] = {}
    for row in rows:
        by_cat.setdefault(row['catalogue'], []).append(row)

    results: dict[str, dict] = {}
    for catalogue in ALL_REPORTED:
        if only and catalogue not in only:
            continue
        cat_rows = by_cat.get(catalogue, [])
        moved = [row for row in cat_rows if row.get('state') == 'moved']
        if not moved:
            results[catalogue] = {'status': 'current', 'pins': len(cat_rows)}
            continue
        if catalogue in ('community_skins', 'cheats', 'shaders'):
            results[catalogue] = {
                'status': 'upstream_moved_needs_review',
                'moved': [{'id': r['id'], 'pinned': r['pinned'][:12], 'head': (r.get('head') or '')[:12]} for r in moved],
            }
            continue
        if dry_run:
            results[catalogue] = {'status': 'would_update', 'moved': [r['id'] for r in moved]}
            continue
        if catalogue == 'skins':
            results[catalogue] = _sync_skins(rows, moved)
        elif catalogue == 's2arm_pso':
            results[catalogue] = _sync_s2arm_pso(moved)
        elif catalogue == 'textures':
            results[catalogue] = _sync_textures(rows, moved)
        elif catalogue == 'enhancements':
            results[catalogue] = _sync_enhancements(moved)

    return {
        'checked_at': dt.datetime.now(dt.timezone.utc).isoformat(),
        'dry_run': dry_run,
        'catalogues': results,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--only', default='', help='comma-separated catalogues: skins,textures,enhancements,s2arm_pso')
    parser.add_argument('--dry-run', action='store_true', help='report moved pins without modifying files')
    parser.add_argument('--json', action='store_true', help='emit structured JSON summary')
    args = parser.parse_args()
    only = {item.strip() for item in args.only.split(',') if item.strip()} or None
    summary = run_sync(only=only, dry_run=args.dry_run)
    if args.json:
        print(json.dumps(summary, indent=2, sort_keys=True))
    else:
        for name, info in summary['catalogues'].items():
            print(f"{name:<14} {info['status']}: {json.dumps(info, sort_keys=True)}")
    failed = [name for name, info in summary['catalogues'].items() if info.get('status') == 'failed']
    updated = [name for name, info in summary['catalogues'].items() if info.get('status') == 'updated']
    if failed and not updated:
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
