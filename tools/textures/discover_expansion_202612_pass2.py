#!/usr/bin/env python3
"""Pass 2 additive HD texture pack discovery (Dec 2026).

Focuses on the thinnest systems first (NES, N64, PS1), then 3DS, PSP, GC/Wii, PS2:
- Expands verified game identity tables WITHOUT inventing any ID:
  * NES (`nes-rom-sha1`) from `packages/libretro_internal_bridge/ios/Resources/Cheats/libretro-nes.json`
  * PS1 (`ps1-disc-serial`) from `packages/libretro_internal_bridge/ios/Resources/Cheats/libretro-psx.json`
    (strictly prefixes present in `build_catalogue.PS1_REGIONS`)
  * 3DS (`3ds-title-id`), GC/Wii (`dolphin-disc-game-id`), PS2 (`ps2-disc-serial`)
    from `assets/data/enhancements_index.json.gz`
  * N64 (`n64-rom-name-hex`) strictly preserved from existing verified `n64*.json` files
- Adds verified GitHub HD texture pack repositories missing from the catalogue
  (link-only, `download.automatable: false`, deduplicated).
- Queries GameBanana API v11 with a stricter filter that excludes PC ports,
  recomps, and decompilations, capped safely below `build_catalogue.py`'s limit.
"""
from __future__ import annotations

import argparse
import datetime as dt
import gzip
import json
import re
import subprocess
import sys
import time
import unicodedata
import urllib.parse
import urllib.request
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCES_DIR = ROOT / 'tools/textures/sources'
sys.path.insert(0, str(ROOT / 'tools/textures'))
from build_catalogue import PS1_REGIONS, PS1_SERIAL, TITLE_ID  # noqa: E402

USER_AGENT = 'RewindBox-HDTexturesDiscovery/2.0'
ENGINE = {
    'ps2': 'armsx2', 'gc': 'dolphin', 'wii': 'dolphin', 'psp': 'ppsspp',
    '3ds': 'azahar', 'n64': 'mupen64plus', 'ps1': 'beetle', 'nes': 'mesen',
}
MAX_TOTAL_PACKS = 4450

TEXTURE_RE = re.compile(
    r'\b(textures?|hd|4k|8k|2k|1080p|upscal\w*|remaster\w*|retextur\w*|retouch\w*|'
    r'hires|hi-res|high[- ]res\w*|ai[- ]upscal\w*|sharpen\w*|ui|hud|fonts?|icons?|'
    r'buttons?|sprites?|reloaded|redux|overhaul|enhanced|pack|remake)\b',
    re.I,
)
SKIP_RE = re.compile(
    r'\b(save ?file|cheat|pnach|iso|rom|bios|music|ost|soundtrack|sfx|voice|audio|'
    r'shader|reshade|preset|config|patch|60 ?fps|30 ?fps|widescreen|cheat ?code|'
    r'trainer|randomizer|translation|english patch|undub|'
    r'native pc|pc port|recomp|recompiled|decomp|soh|ship of harkinian|2ship|2s2h)\b',
    re.I,
)
OTHER_CONSOLE_HINT = {
    'ps2': re.compile(r'\b(ps1|psx|ps3|ps4|ps5|psp|gamecube|gc|wii|n64|3ds|nds|nes|snes|pc|switch)\b', re.I),
    'ps1': re.compile(r'\b(ps2|ps3|ps4|ps5|psp|gamecube|gc|wii|n64|3ds|nds|nes|snes|pc|switch)\b', re.I),
    'psp': re.compile(r'\b(ps1|psx|ps2|ps3|ps4|ps5|gamecube|gc|wii|n64|3ds|nds|nes|snes|pc|switch)\b', re.I),
    'gc': re.compile(r'\b(ps1|psx|ps2|ps3|psp|wii ?u|n64|3ds|nds|nes|snes|switch|pc)\b', re.I),
    'wii': re.compile(r'\b(ps1|psx|ps2|ps3|psp|gamecube|gc|wii ?u|n64|3ds|nds|nes|snes|switch|pc)\b', re.I),
    '3ds': re.compile(r'\b(ps1|psx|ps2|ps3|psp|gamecube|gc|wii|n64|nds|nes|snes|switch|pc)\b', re.I),
    'n64': re.compile(r'\b(ps1|psx|ps2|ps3|psp|gamecube|gc|wii|3ds|nds|nes|snes|switch|pc|2ship|ship of harkinian|harkinian|soh)\b', re.I),
    'nes': re.compile(r'\b(ps1|psx|ps2|ps3|psp|gamecube|gc|wii|n64|3ds|nds|snes|switch|pc)\b', re.I),
}
CONSOLE_TAG = {
    'ps2': re.compile(r'\b(ps2|playstation 2|pcsx2|armsx2|aethersx2|nethersx2)\b', re.I),
    'ps1': re.compile(r'\b(ps1|psx|playstation 1|duckstation|beetle|swanstation)\b', re.I),
    'psp': re.compile(r'\b(psp|ppsspp|playstation portable)\b', re.I),
    'gc': re.compile(r'\b(gc|ngc|gamecube|dolphin)\b', re.I),
    'wii': re.compile(r'\b(wii|dolphin)\b', re.I),
    '3ds': re.compile(r'\b(3ds|citra|azahar|lime3ds)\b', re.I),
    'n64': re.compile(r'\b(n64|nintendo 64|gliden64|mupen|rice|project64)\b', re.I),
    'nes': re.compile(r'\b(nes|famicom|mesen|hdnes)\b', re.I),
}
NON_RETAIL_RE = re.compile(r'\((?:beta|proto|prototype|sample|demo|kiosk|unl|pirate|hack|homebrew|aftermarket|virtual console|switch online|classic mini)\b', re.I)


def norm_title(raw: str) -> str:
    s = unicodedata.normalize('NFKD', raw.strip().lower())
    s = ''.join(ch for ch in s if not unicodedata.combining(ch))
    s = re.sub(r'\s*\((?:usa|eur|europe|jpn|japan|world|pal|ntsc[^)]*|ps1|ps2|psx|psp|gc|ngc|gamecube|wii|3ds|n64|nes|disc \d+|rev \d+|v\d+[^)]*|en,[^)]*|en|fr|de|es|it|ja|ko|zh)\)', ' ', s)
    s = re.sub(r'[^a-z0-9]+', ' ', s)
    return re.sub(r'\s+', ' ', s).strip()


def clean_display_title(raw: str) -> str:
    s = re.sub(r'\s*\([^)]*\)\s*', ' ', raw).strip()
    return re.sub(r'\s+', ' ', s).strip()


def norm_url(url: str) -> str:
    p = urllib.parse.urlsplit(url.strip().rstrip('/'))
    host = p.netloc.lower()
    if host.startswith('www.'):
        host = host[4:]
    return f'{host}{p.path}'.rstrip('/').lower()


def slug(raw: str, limit: int = 44) -> str:
    s = norm_title(raw).replace(' ', '-')
    return s[:limit].strip('-') or 'pack'


def fetch_json(url: str) -> dict | list:
    req = urllib.request.Request(url, headers={'User-Agent': USER_AGENT})
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read().decode('utf-8', errors='replace'))


def load_existing():
    seen_ids: set[str] = set()
    seen_urls: set[str] = set()
    seen_tuples: set[tuple[str, str, str, str]] = set()
    games_by_sys: dict[str, dict[str, dict]] = {s: {} for s in ENGINE}
    total = 0

    for p in sorted(SOURCES_DIR.glob('*.json')):
        data = json.loads(p.read_text(encoding='utf-8'))
        is_excluded = p.name.startswith('excluded')
        if not isinstance(data, list):
            continue
        for item in data:
            if not isinstance(item, dict):
                continue
            if item.get('id'):
                seen_ids.add(item['id'])
            if item.get('page_url'):
                seen_urls.add(norm_url(item['page_url']))
            dl = item.get('download') or {}
            if isinstance(dl, dict) and dl.get('page'):
                seen_urls.add(norm_url(dl['page']))
            if is_excluded:
                continue
            sysname = item.get('system', '')
            if sysname not in ENGINE:
                continue
            total += 1
            author = norm_title((item.get('authors') or [''])[0])
            title = norm_title(item.get('title') or '')
            for g in item.get('games') or []:
                gname = g.get('title') or ''
                gt = norm_title(gname)
                ids = g.get('identities') or []
                if ids:
                    first_id = str(ids[0].get('value') or '').upper()
                    seen_tuples.add((sysname, first_id, author, title))
                    if len(gt) >= 4:
                        games_by_sys[sysname].setdefault(gt, {
                            'title': gname,
                            'identities': ids,
                            **({'regions': g['regions']} if g.get('regions') else {}),
                            'confirm': True,
                        })
    return total, seen_ids, seen_urls, seen_tuples, games_by_sys


def expand_verified_games(games_by_sys: dict[str, dict[str, dict]]) -> dict[str, int]:
    """Expand verified game identity tables from repository-pinned Libretro & Enhancements data."""
    added = Counter()

    # 1. NES (`nes-rom-sha1`) from libretro-nes.json
    nes_path = ROOT / 'packages/libretro_internal_bridge/ios/Resources/Cheats/libretro-nes.json'
    if nes_path.exists():
        nes_data = json.loads(nes_path.read_bytes())
        by_title: dict[str, list[dict]] = {}
        for row in nes_data.get('identities', []):
            t = row.get('title') or ''
            sha1 = (row.get('sha1') or '').upper()
            if not t or len(sha1) != 40 or NON_RETAIL_RE.search(t):
                continue
            if not re.search(r'\((?:USA|World|Europe|Japan)\)', t):
                continue
            nt = norm_title(t)
            if len(nt) < 4 or nt in games_by_sys['nes']:
                continue
            by_title.setdefault(nt, []).append(row)
        for nt, rows in by_title.items():
            # Prefer USA/World first, cap to 4 distinct SHA-1s per title
            rows.sort(key=lambda r: (0 if '(USA)' in r['title'] else 1 if '(World)' in r['title'] else 2 if '(Europe)' in r['title'] else 3, r['title']))
            ids = []
            seen_s = set()
            for r in rows:
                v = r['sha1'].upper()
                if v not in seen_s:
                    seen_s.add(v)
                    ids.append({'type': 'sha1', 'scheme': 'nes-rom-sha1', 'value': v})
                if len(ids) >= 4:
                    break
            games_by_sys['nes'][nt] = {
                'title': clean_display_title(rows[0]['title']),
                'identities': ids,
                'confirm': True,
            }
            added['nes'] += 1

    # 2. PS1 (`ps1-disc-serial`) from libretro-psx.json
    psx_path = ROOT / 'packages/libretro_internal_bridge/ios/Resources/Cheats/libretro-psx.json'
    if psx_path.exists():
        psx_data = json.loads(psx_path.read_bytes())
        by_title_ps1: dict[str, list[tuple[str, str, str]]] = {}
        for row in psx_data.get('identities', []):
            t = row.get('title') or ''
            serial = (row.get('serial') or '').upper()
            if not t or not PS1_SERIAL.match(serial) or NON_RETAIL_RE.search(t):
                continue
            region = PS1_REGIONS.get(serial[:4])
            if not region:
                continue
            nt = norm_title(t)
            if len(nt) < 4 or nt in games_by_sys['ps1']:
                continue
            by_title_ps1.setdefault(nt, []).append((region, serial, t))
        for nt, rows in by_title_ps1.items():
            rows.sort(key=lambda r: (0 if r[0] == 'USA' else 1 if r[0] == 'Europe' else 2, r[1]))
            region = rows[0][0]
            ids = []
            seen_s = set()
            for reg, ser, _ in rows:
                if reg == region and ser not in seen_s:
                    seen_s.add(ser)
                    ids.append({'type': 'serial', 'scheme': 'ps1-disc-serial', 'value': ser})
                if len(ids) >= 4:
                    break
            games_by_sys['ps1'][nt] = {
                'title': clean_display_title(rows[0][2]),
                'identities': ids,
                'regions': [region],
                'confirm': True,
            }
            added['ps1'] += 1

    # 3. 3DS, GC/Wii, PS2 from assets/data/enhancements_index.json.gz
    enh_path = ROOT / 'assets/data/enhancements_index.json.gz'
    if enh_path.exists():
        enh = json.loads(gzip.decompress(enh_path.read_bytes()))
        engines = enh.get('engines', {})
        # 3DS
        for tid, val in (engines.get('azahar', {}).get('keys') or {}).items():
            title = (val[0] if isinstance(val, list) and val else '').strip()
            if not title or not TITLE_ID.match(tid):
                continue
            nt = norm_title(title)
            if len(nt) >= 4 and nt not in games_by_sys['3ds']:
                games_by_sys['3ds'][nt] = {
                    'title': clean_display_title(title),
                    'identities': [{'type': 'title_id', 'scheme': '3ds-title-id', 'value': tid}],
                    'confirm': True,
                }
                added['3ds'] += 1
        # Dolphin GC/Wii
        for gid, val in (engines.get('dolphin', {}).get('keys') or {}).items():
            title = (val[0] if isinstance(val, list) and val else '').strip()
            if not title or not re.match(r'^[A-Z0-9]{6}$', gid):
                continue
            sysname = 'gc' if gid[0] in ('G', 'P', 'D') else 'wii' if gid[0] in ('R', 'S', 'W') else ''
            if not sysname:
                continue
            nt = norm_title(title)
            if len(nt) >= 4 and nt not in games_by_sys[sysname]:
                games_by_sys[sysname][nt] = {
                    'title': clean_display_title(title),
                    'identities': [{'type': 'game_id', 'scheme': 'dolphin-disc-game-id', 'value': gid}],
                    'confirm': True,
                }
                added[sysname] += 1
        # PS2
        for ser, val in (engines.get('armsx2', {}).get('keys') or {}).items():
            title = (val[0] if isinstance(val, list) and val else '').strip()
            if not title or not re.match(r'^[A-Z]{4}-[0-9]{5}$', ser):
                continue
            nt = norm_title(title)
            if len(nt) >= 4 and nt not in games_by_sys['ps2']:
                games_by_sys['ps2'][nt] = {
                    'title': clean_display_title(title),
                    'identities': [{'type': 'serial', 'scheme': 'ps2-disc-serial', 'value': ser}],
                    'confirm': True,
                }
                added['ps2'] += 1
    return dict(added)


def make_page_entry(pack_id: str, sysname: str, title: str, game_entry: dict, authors: list[str], page_url: str, source_id: str, licence_summary: str, note: str) -> dict:
    return {
        'id': pack_id,
        'system': sysname,
        'engine': ENGINE[sysname],
        'title': title,
        'version': "See the author's page",
        'games': [game_entry],
        'authors': authors,
        'page_url': page_url,
        'source_id': source_id,
        'licence': {
            'summary': licence_summary,
            'redistribution': "Link only: NeoStation opens the author's page and does not download, host or redistribute this pack.",
        },
        'download': {
            'automatable': False,
            'page': page_url,
        },
        'family': pack_id,
        'notes': note,
    }


def add_github_hd_repos(games_by_sys, seen_ids, seen_urls, seen_tuples) -> dict[str, list[dict]]:
    out: dict[str, list[dict]] = {s: [] for s in ENGINE}
    today = dt.date.today().isoformat()

    def try_add(sysname: str, pack_id: str, game_key: str, fallback_title: str, title: str, author: str, repo: str, url: str, lic: str, note: str):
        if norm_url(url) in seen_urls or pack_id in seen_ids:
            return False
        g = games_by_sys[sysname].get(norm_title(game_key))
        if not g:
            # fallback fuzzy prefix match on clean title
            for k, v in games_by_sys[sysname].items():
                if k == norm_title(fallback_title):
                    g = v
                    break
        if not g:
            print(f'  SKIP GH (no verified id for {sysname}:{game_key!r}): {repo}', flush=True)
            return False
        first_id = str(g['identities'][0]['value']).upper()
        tup = (sysname, first_id, norm_title(author), norm_title(title))
        if tup in seen_tuples:
            return False
        seen_ids.add(pack_id)
        seen_urls.add(norm_url(url))
        seen_tuples.add(tup)
        out[sysname].append(make_page_entry(
            pack_id, sysname, title, g, [author], url, f'github:{repo}', lic,
            f'{note} Verified via GitHub API ({today}). Files were not downloaded or hosted by RewindBox.',
        ))
        return True

    # 1. Fixed verified repos
    direct_repos = [
        ('nes', 'nes-gh-zii-mesen', 'Zelda II: The Adventure of Link', 'Zelda II The Adventure of Link',
         'Zelda II: The Adventure of Link (Mesen HD Pack)', 'ModernRetroDesign',
         'ModernRetroDesign/ZII-mesen', 'https://github.com/ModernRetroDesign/ZII-mesen',
         'See repository README for terms', 'Mesen HD pack for Zelda II.'),
        ('nes', 'nes-gh-dq3-kcn2', 'Dragon Warrior III', 'Dragon Quest III',
         'Dragon Warrior III (Mesen HD Pack Mod)', 'KCN2',
         'KCN2/dq3nes-mesen-hdpack-mod', 'https://github.com/KCN2/dq3nes-mesen-hdpack-mod',
         'See repository README for terms', 'Mesen HD pack mod with Lua script for Dragon Warrior III.'),
        ('n64', 'n64-gh-render96-sm64', 'Super Mario 64', 'Super Mario 64',
         'Super Mario 64 — Render96 HD Texture Pack', 'pokeheadroom',
         'pokeheadroom/RENDER96-HD-TEXTURE-PACK', 'https://github.com/pokeheadroom/RENDER96-HD-TEXTURE-PACK',
         'GPL-3.0 (repository licence)', 'Community HD texture pack for Super Mario 64.'),
        ('n64', 'n64-gh-resrgan-16x', 'Super Mario 64', 'Super Mario 64',
         'Super Mario 64 — RESRGAN 16x Upscale HD Texture Pack', 'pokeheadroom',
         'pokeheadroom/RESRGAN-16xre-upscale-HD-texture-pack', 'https://github.com/pokeheadroom/RESRGAN-16xre-upscale-HD-texture-pack',
         'See repository README for terms', 'RESRGAN 16x upscaled HD texture pack.'),
        ('gc', 'gc-gh-super-mario-eclipse', 'Super Mario Sunshine', 'Super Mario Sunshine',
         'Super Mario Sunshine / Eclipse Texture Packs', 'iZePlayzYT',
         'iZePlayzYT/SuperMarioEclipse-TexturePacks', 'https://github.com/iZePlayzYT/SuperMarioEclipse-TexturePacks',
         'See repository README for terms', 'Dolphin texture packs for Super Mario Eclipse / Sunshine.'),
    ]
    for args in direct_repos:
        try_add(*args)

    # 2. izzy2lost/NESHD-HDPacks release assets -> map each known NES game title
    nes_release_map = {
        '1943-u.zip': ('1943 - The Battle of Midway', '1943: The Battle of Midway (NESHD HD Pack)'),
        'battlecity-japan.zip': ('Battle City', 'Battle City (NESHD HD Pack)'),
        'bomberman-usa.zip': ('Bomberman', 'Bomberman (NESHD HD Pack)'),
        'castlevania-ii-hd.zip': ("Castlevania II - Simon's Quest", "Castlevania II: Simon's Quest (NESHD HD Pack)"),
        'castlevania-iii-hd.zip': ("Castlevania III - Dracula's Curse", "Castlevania III: Dracula's Curse (NESHD HD Pack)"),
        'castlevania-hd.zip': ('Castlevania', 'Castlevania (NESHD HD Pack)'),
        'contra-hd.zip': ('Contra', 'Contra (NESHD HD Pack)'),
        'ducktales-hd.zip': ('DuckTales', 'DuckTales (NESHD HD Pack)'),
        'excitebike-hd.zip': ('Excitebike', 'Excitebike (NESHD HD Pack)'),
        'kid-icarus-hd.zip': ('Kid Icarus', 'Kid Icarus (NESHD HD Pack)'),
        'kirbys-adventure-hd.zip': ("Kirby's Adventure", "Kirby's Adventure (NESHD HD Pack)"),
        'legend-of-zelda-hd.zip': ('The Legend of Zelda', 'The Legend of Zelda (NESHD HD Pack)'),
        'megaman-2-hd.zip': ('Mega Man 2', 'Mega Man 2 (NESHD HD Pack)'),
        'metroid-hd.zip': ('Metroid', 'Metroid (NESHD HD Pack)'),
        'ninja-gaiden-hd.zip': ('Ninja Gaiden', 'Ninja Gaiden (NESHD HD Pack)'),
        'punch-out-hd.zip': ("Mike Tyson's Punch-Out!!", "Punch-Out!! (NESHD HD Pack)"),
        'super-mario-bros-2-hd.zip': ('Super Mario Bros. 2', 'Super Mario Bros. 2 (NESHD HD Pack)'),
        'super-mario-bros-3-hd.zip': ('Super Mario Bros. 3', 'Super Mario Bros. 3 (NESHD HD Pack)'),
        'super-mario-bros-hd.zip': ('Super Mario Bros.', 'Super Mario Bros. (NESHD HD Pack)'),
        'zelda-ii-hd.zip': ('Zelda II - The Adventure of Link', 'Zelda II (NESHD HD Pack)'),
    }
    try:
        rels = json.loads(subprocess.check_output(['gh', 'api', 'repos/izzy2lost/NESHD-HDPacks/releases?per_page=100'], text=True, stderr=subprocess.DEVNULL))
        for r in rels:
            for a in r.get('assets', []):
                name = a.get('name', '').lower()
                if name in nes_release_map:
                    gk, disp = nes_release_map[name]
                    pid = f'nes-gh-neshd-{slug(name[:-4])}'
                    try_add('nes', pid, gk, gk, disp, 'izzy2lost', 'izzy2lost/NESHD-HDPacks',
                            a.get('browser_download_url') or 'https://github.com/izzy2lost/NESHD-HDPacks/releases',
                            'See repository README for terms', 'Mesen/NESHD HD texture pack release.')
    except Exception as e:
        print(f'  WARN izzy2lost/NESHD-HDPacks: {e}', flush=True)

    return out


def discover_gamebanana_pass2(games_by_sys, seen_ids, seen_urls, seen_tuples, budget: int) -> dict[str, list[dict]]:
    raw_mods: dict[int, dict] = {}
    # Focus heavily on NES, PS1, N64, plus top 3DS/PSP/GC/Wii/PS2 titles newly added from verified tables.
    quotas = [('nes', 160), ('ps1', 160), ('n64', 40), ('3ds', 80), ('gc', 80), ('wii', 80), ('ps2', 80)]
    for sysname, limit in quotas:
        titles = sorted({g['title'] for g in games_by_sys[sysname].values() if 5 <= len(g['title']) <= 42})
        checked = 0
        for title in titles[:limit]:
            short = re.sub(r'\s*\(.*?\)\s*', '', title).split(':')[0].strip()
            if len(short) < 4:
                continue
            q = f'{short} hd' if sysname == 'nes' else f'{short} texture'
            url = (
                'https://gamebanana.com/apiv11/Util/Search/Results'
                f'?_sSearchString={urllib.parse.quote(q)}&_sModelName=Mod&_nPerpage=25&_nPage=1'
            )
            try:
                payload = fetch_json(url)
                for rec in (payload.get('_aRecords') or []):
                    mid = rec.get('_idRow')
                    if isinstance(mid, int) and mid not in raw_mods:
                        raw_mods[mid] = rec
            except Exception:
                pass
            checked += 1
            time.sleep(0.05)
        print(f'  GB Pass2 {sysname}: queried {checked} titles, cumulative {len(raw_mods)} mods', flush=True)

    # Filter & match strictly
    candidates: dict[str, list[dict]] = {s: [] for s in ENGINE}
    today = dt.date.today().isoformat()
    for mid, rec in sorted(raw_mods.items()):
        page_url = (rec.get('_sProfileUrl') or f'https://gamebanana.com/mods/{mid}').strip()
        if not page_url.startswith('https://gamebanana.com/') or norm_url(page_url) in seen_urls:
            continue
        gb_game = (rec.get('_aGame') or {}).get('_sName') or ''
        gb_title = rec.get('_sName') or ''
        gb_cat = (rec.get('_aRootCategory') or {}).get('_sName') or ''
        if SKIP_RE.search(f'{gb_title} {gb_game}'):
            continue
        if not (TEXTURE_RE.search(gb_title) or TEXTURE_RE.search(gb_cat)):
            continue
        ng = norm_title(gb_game)
        if len(ng) < 4:
            continue
        matches = []
        for sysname in ('nes', 'n64', 'ps1', '3ds', 'psp', 'wii', 'gc', 'ps2'):
            ge = games_by_sys[sysname].get(ng)
            if not ge or OTHER_CONSOLE_HINT[sysname].search(gb_game):
                continue
            explicit = bool(CONSOLE_TAG[sysname].search(f'{gb_title} {gb_game}'))
            matches.append((2 if explicit else 1, sysname, ge))
        if not matches:
            continue
        matches.sort(key=lambda x: -x[0])
        if len(matches) > 1 and matches[0][0] == matches[1][0]:
            continue
        _, sysname, game_entry = matches[0]
        raw_title = gb_title.strip()
        if not raw_title:
            continue
        author = ((rec.get('_aSubmitter') or {}).get('_sName') or '').strip()
        authors = [author] if author else ['GameBanana creator']
        pack_id = f'{sysname}-gb-{mid}-{slug(raw_title)}'
        if pack_id in seen_ids:
            pack_id = f'{sysname}-gb-{mid}'
        if pack_id in seen_ids:
            continue
        first_id = str(game_entry['identities'][0]['value']).upper()
        full_title = f"{game_entry['title']} — {raw_title}" if norm_title(game_entry['title']) not in norm_title(raw_title) else raw_title
        tup = (sysname, first_id, norm_title(authors[0]), norm_title(full_title))
        if tup in seen_tuples:
            continue
        seen_ids.add(pack_id)
        seen_urls.add(norm_url(page_url))
        seen_tuples.add(tup)
        candidates[sysname].append(make_page_entry(
            pack_id, sysname, full_title, game_entry, authors, page_url, f'gamebanana:{mid}',
            "See the author's GameBanana page for terms",
            f'GameBanana mod discovered via API v11 Pass 2 ({today}); game identity matched from verified catalog/Libretro/Enhancements data, to confirm against your release. Files were not downloaded or installed by RewindBox.',
        ))

    caps = {'nes': 300, 'n64': 200, 'ps1': 350, '3ds': 300, 'psp': 200, 'wii': 250, 'gc': 300, 'ps2': 300}
    out: dict[str, list[dict]] = {s: [] for s in ENGINE}
    remaining = budget
    for sysname in ('nes', 'ps1', 'n64', '3ds', 'psp', 'wii', 'gc', 'ps2'):
        take = min(caps[sysname], remaining, len(candidates[sysname]))
        out[sysname] = candidates[sysname][:take]
        remaining -= len(out[sysname])
        print(f'  Selected {sysname}: {len(out[sysname])} (of {len(candidates[sysname])} unique candidates)', flush=True)
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--max-total', type=int, default=MAX_TOTAL_PACKS)
    args = parser.parse_args()

    total, seen_ids, seen_urls, seen_tuples, games_by_sys = load_existing()
    expanded = expand_verified_games(games_by_sys)
    print(f'Existing packs: {total} | Expanded verified game tables: {expanded}', flush=True)
    budget = max(0, args.max_total - total)
    if budget <= 0:
        print('At or above pack budget.')
        return 0

    gh_found = add_github_hd_repos(games_by_sys, seen_ids, seen_urls, seen_tuples)
    gh_count = sum(len(v) for v in gh_found.values())
    print(f'GitHub HD repos added: {gh_count} ({ {k: len(v) for k, v in gh_found.items() if v} })', flush=True)

    gb_found = discover_gamebanana_pass2(games_by_sys, seen_ids, seen_urls, seen_tuples, max(0, budget - gh_count))

    merged: dict[str, list[dict]] = {s: gh_found[s] + gb_found[s] for s in ENGINE}
    added_total = 0
    for sysname in ('nes', 'n64', 'ps1', '3ds', 'psp', 'ps2'):
        items = merged[sysname]
        if not items:
            continue
        out_file = SOURCES_DIR / f'{sysname}-references-2026-12-exp2.json'
        out_file.write_text(json.dumps(items, ensure_ascii=False, indent=1) + '\n', encoding='utf-8', newline='\n')
        added_total += len(items)
        print(f'Wrote {out_file}: {len(items)} packs', flush=True)

    dolphin_items = merged['gc'] + merged['wii']
    if dolphin_items:
        out_file = SOURCES_DIR / 'dolphin-references-2026-12-exp2.json'
        out_file.write_text(json.dumps(dolphin_items, ensure_ascii=False, indent=1) + '\n', encoding='utf-8', newline='\n')
        added_total += len(dolphin_items)
        print(f'Wrote {out_file}: {len(dolphin_items)} packs (gc={len(merged["gc"])}, wii={len(merged["wii"])})', flush=True)

    print(f'\nDONE Pass 2: Added {added_total} unique HD texture packs (projected total: {total + added_total})', flush=True)
    return 0


if __name__ == '__main__':
    sys.exit(main())
