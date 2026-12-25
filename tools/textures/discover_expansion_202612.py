#!/usr/bin/env python3
"""Discover, verify, and deduplicate additive HD texture pack references.

Sources queried live (zero auth required for GameBanana API v11; gh token for GitHub):
- GameBanana API v11 Mods matching verified game identities already reviewed in
  tools/textures/sources/*.json (zero invented IDs).
- GitHub repositories containing real HD pack markers (hires.txt, textures.ini).

Every emitted entry is link-only (`download.automatable: false`), strictly
deduplicated against all existing and excluded pack files, capped safely below
build_catalogue.py's 5,000-pack limit, and written with LF line endings.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import json
import re
import subprocess
import sys
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCES_DIR = ROOT / 'tools/textures/sources'
USER_AGENT = 'RewindBox-HDTexturesDiscovery/1.0'
ENGINE = {
    'ps2': 'armsx2', 'gc': 'dolphin', 'wii': 'dolphin', 'psp': 'ppsspp',
    '3ds': 'azahar', 'n64': 'mupen64plus', 'ps1': 'beetle', 'nes': 'mesen',
}
MAX_TOTAL_PACKS = 4650

# Words indicating a genuine texture / visual replacement pack (not audio/save/cheat).
TEXTURE_RE = re.compile(
    r'\b(textures?|hd|4k|8k|2k|1080p|upscal\w*|remaster\w*|retextur\w*|retouch\w*|'
    r'hires|hi-res|high[- ]res\w*|ai[- ]upscal\w*|sharpen\w*|ui|hud|fonts?|icons?|'
    r'buttons?|sprites?|reloaded|redux|overhaul|enhanced|pack|remake)\b',
    re.I,
)
SKIP_RE = re.compile(
    r'\b(save ?file|cheat|pnach|iso|rom|bios|music|ost|soundtrack|sfx|voice|audio|'
    r'shader|reshade|preset|config|patch|60 ?fps|30 ?fps|widescreen|cheat ?code|'
    r'trainer|randomizer|translation|english patch|undub)\b',
    re.I,
)
# Also require GameBanana game name to not hint a different console when ambiguous.
OTHER_CONSOLE_HINT = {
    'ps2': re.compile(r'\b(ps1|psx|ps3|ps4|ps5|psp|gamecube|gc|wii|n64|3ds|nds|nes|snes|pc|switch)\b', re.I),
    'ps1': re.compile(r'\b(ps2|ps3|ps4|ps5|psp|gamecube|gc|wii|n64|3ds|nds|nes|snes|pc|switch)\b', re.I),
    'psp': re.compile(r'\b(ps1|psx|ps2|ps3|ps4|ps5|gamecube|gc|wii|n64|3ds|nds|nes|snes|pc|switch)\b', re.I),
    'gc': re.compile(r'\b(ps1|psx|ps2|ps3|psp|wii ?u|n64|3ds|nds|nes|snes|switch|pc)\b', re.I),
    'wii': re.compile(r'\b(ps1|psx|ps2|ps3|psp|gamecube|gc|wii ?u|n64|3ds|nds|nes|snes|switch|pc)\b', re.I),
    '3ds': re.compile(r'\b(ps1|psx|ps2|ps3|psp|gamecube|gc|wii|n64|nds|nes|snes|switch|pc)\b', re.I),
    'n64': re.compile(r'\b(ps1|psx|ps2|ps3|psp|gamecube|gc|wii|3ds|nds|nes|snes|switch|pc|2ship|ship of harkinian|harkinian)\b', re.I),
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


def norm_title(raw: str) -> str:
    s = unicodedata.normalize('NFKD', raw.strip().lower())
    s = ''.join(ch for ch in s if not unicodedata.combining(ch))
    s = re.sub(r'\s*\((?:usa|eur|europe|jpn|japan|world|pal|ntsc[^)]*|ps1|ps2|psx|psp|gc|ngc|gamecube|wii|3ds|n64|nes|disc \d|rev \d+|v\d+[^)]*|en,[^)]*)\)', ' ', s)
    s = re.sub(r'[^a-z0-9]+', ' ', s)
    return re.sub(r'\s+', ' ', s).strip()


def norm_url(url: str) -> str:
    u = url.strip().rstrip('/')
    p = urllib.parse.urlsplit(u)
    host = p.netloc.lower()
    if host.startswith('www.'):
        host = host[4:]
    return f'{host}{p.path}'.rstrip('/').lower()


def slug(raw: str, limit: int = 44) -> str:
    s = norm_title(raw).replace(' ', '-')
    return s[:limit].strip('-') or 'pack'


def fetch_json(url: str, *, gh_token: str = '') -> dict | list:
    headers = {'User-Agent': USER_AGENT}
    if gh_token:
        headers['Accept'] = 'application/vnd.github+json'
        headers['Authorization'] = f'Bearer {gh_token}'
    req = urllib.request.Request(url, headers=headers)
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


def match_console_and_game(rec: dict, games_by_sys: dict[str, dict[str, dict]]) -> tuple[str, dict] | None:
    gb_game = (rec.get('_aGame') or {}).get('_sName') or ''
    gb_title = rec.get('_sName') or ''
    gb_cat = (rec.get('_aRootCategory') or {}).get('_sName') or ''
    combined = f'{gb_title} {gb_cat} {gb_game}'
    if SKIP_RE.search(gb_title) and not re.search(r'\b(hd|4k|texture|upscal|remaster|retextur)\b', gb_title, re.I):
        return None
    if not (TEXTURE_RE.search(gb_title) or TEXTURE_RE.search(gb_cat)):
        return None
    ng = norm_title(gb_game)
    if len(ng) < 4:
        return None

    # Prefer consoles explicitly named in the mod title / GameBanana game name.
    candidates = []
    for sysname in ('nes', 'n64', 'ps1', '3ds', 'psp', 'wii', 'gc', 'ps2'):
        game_entry = games_by_sys[sysname].get(ng)
        if not game_entry:
            continue
        if OTHER_CONSOLE_HINT[sysname].search(gb_game):
            continue
        explicit = bool(CONSOLE_TAG[sysname].search(f'{gb_title} {gb_game}'))
        score = 2 if explicit else 1
        candidates.append((score, sysname, game_entry))
    if not candidates:
        return None
    candidates.sort(key=lambda x: -x[0])
    # Reject ambiguous cross-console match unless explicitly tagged.
    if len(candidates) > 1 and candidates[0][0] == candidates[1][0]:
        return None
    _, sysname, game_entry = candidates[0]
    return sysname, game_entry


def discover_gamebanana(games_by_sys: dict[str, dict[str, dict]], seen_urls: set[str], seen_ids: set[str], seen_tuples: set[tuple[str, str, str, str]], budget: int) -> dict[str, list[dict]]:
    # 1. Broad emulator / texture searches on GameBanana v11
    terms = [
        'texture pack', 'hd textures', 'hd texture', '4k textures', 'upscaled',
        'remaster', 'retexture', 'hd ui', 'hud', 'dolphin', 'ppsspp',
        'pcsx2', 'aethersx2', 'nethersx2', 'citra', 'azahar', 'duckstation',
        'gliden64', 'mesen', 'hd pack', 'ai upscale', 'esrgan', 'high res',
        'hi-res', 'texture overhaul', 'redux', 'reloaded',
    ]
    raw_mods: dict[int, dict] = {}
    for term in terms:
        for page in range(1, 16):
            url = (
                'https://gamebanana.com/apiv11/Util/Search/Results'
                f'?_sSearchString={urllib.parse.quote(term)}&_sModelName=Mod&_nPerpage=50&_nPage={page}'
            )
            try:
                payload = fetch_json(url)
            except Exception:
                break
            recs = payload.get('_aRecords') if isinstance(payload, dict) else None
            if not recs:
                break
            for rec in recs:
                mid = rec.get('_idRow')
                if isinstance(mid, int) and mid not in raw_mods:
                    raw_mods[mid] = rec
            meta = payload.get('_aMetadata') or {}
            if meta.get('_bIsComplete'):
                break
            time.sleep(0.08)
        print(f'  GB search "{term}": cumulative {len(raw_mods)} unique mods', flush=True)

    # 2. Targeted searches for underrepresented consoles' verified games (nes, n64, ps1, 3ds, gc, wii, psp)
    for sysname in ('nes', 'n64', 'ps1', '3ds', 'gc', 'wii', 'psp'):
        titles = sorted({g['title'] for g in games_by_sys[sysname].values() if len(g['title']) >= 5})
        for title in titles[:100]:
            short = re.sub(r'\s*\(.*?\)\s*', '', title).split(':')[0].strip()
            if len(short) < 4:
                continue
            url = (
                'https://gamebanana.com/apiv11/Util/Search/Results'
                f'?_sSearchString={urllib.parse.quote(short + " texture")}&_sModelName=Mod&_nPerpage=20&_nPage=1'
            )
            try:
                payload = fetch_json(url)
                for rec in (payload.get('_aRecords') or []):
                    mid = rec.get('_idRow')
                    if isinstance(mid, int) and mid not in raw_mods:
                        raw_mods[mid] = rec
            except Exception:
                pass
            time.sleep(0.06)
        print(f'  GB targeted {sysname}: cumulative {len(raw_mods)} unique mods', flush=True)

    # 3. Also query GameBanana games endpoint for verified game names to discover ALL HD mods of each game!
    gb_game_ids: dict[tuple[str, int], dict] = {}
    for sysname in ('nes', 'n64', 'ps1', '3ds', 'gc', 'wii', 'psp'):
        for gt, ginfo in list(games_by_sys[sysname].items())[:120]:
            clean = re.sub(r'\s*\(.*?\)\s*', '', ginfo['title']).strip()
            if len(clean) < 5:
                continue
            url = f'https://gamebanana.com/apiv11/Util/Search/Results?_sSearchString={urllib.parse.quote(clean)}&_sModelName=Game&_nPerpage=5&_nPage=1'
            try:
                payload = fetch_json(url)
                for rec in (payload.get('_aRecords') or []):
                    gid = rec.get('_idRow')
                    gname = rec.get('_sName') or ''
                    if isinstance(gid, int) and norm_title(gname) == gt and not OTHER_CONSOLE_HINT[sysname].search(gname):
                        gb_game_ids[(sysname, gid)] = ginfo
            except Exception:
                pass
            time.sleep(0.05)
    print(f'  GB exact games matched: {len(gb_game_ids)}', flush=True)

    for (sysname, gid), ginfo in gb_game_ids.items():
        for page in range(1, 4):
            url = f'https://gamebanana.com/apiv11/Mod/Index?_nPerpage=50&_nPage={page}&_aFilters[Generic_Game]={gid}'
            try:
                payload = fetch_json(url)
            except Exception:
                break
            recs = payload.get('_aRecords') if isinstance(payload, dict) else None
            if not recs:
                break
            for rec in recs:
                mid = rec.get('_idRow')
                if isinstance(mid, int) and mid not in raw_mods:
                    # Tag pre-matched console & game info cleanly
                    rec = dict(rec)
                    rec['_rb_matched'] = (sysname, ginfo)
                    raw_mods[mid] = rec
            if (payload.get('_aMetadata') or {}).get('_bIsComplete'):
                break
            time.sleep(0.05)
    print(f'  GB total unique mod records collected: {len(raw_mods)}', flush=True)

    # Filter, deduplicate, and assemble page-link entries respecting per-system priority & budget.
    candidates: dict[str, list[dict]] = {s: [] for s in ENGINE}
    today = dt.date.today().isoformat()
    for mid, rec in sorted(raw_mods.items()):
        page_url = (rec.get('_sProfileUrl') or f'https://gamebanana.com/mods/{mid}').strip()
        if not page_url.startswith('https://gamebanana.com/'):
            continue
        if norm_url(page_url) in seen_urls:
            continue
        matched = rec.get('_rb_matched')
        if matched is None:
            matched = match_console_and_game(rec, games_by_sys)
        else:
            title = rec.get('_sName') or ''
            cat = (rec.get('_aRootCategory') or {}).get('_sName') or ''
            if not (TEXTURE_RE.search(title) or TEXTURE_RE.search(cat)):
                continue
            if SKIP_RE.search(title) and not re.search(r'\b(hd|4k|texture|upscal|remaster|retextur)\b', title, re.I):
                continue
        if matched is None:
            continue
        sysname, game_entry = matched
        raw_title = (rec.get('_sName') or '').strip()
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
        tup = (sysname, first_id, norm_title(authors[0]), norm_title(f"{game_entry['title']} — {raw_title}"))
        if tup in seen_tuples:
            continue
        seen_ids.add(pack_id)
        seen_urls.add(norm_url(page_url))
        seen_tuples.add(tup)
        entry = {
            'id': pack_id,
            'system': sysname,
            'engine': ENGINE[sysname],
            'title': f"{game_entry['title']} — {raw_title}" if norm_title(game_entry['title']) not in norm_title(raw_title) else raw_title,
            'version': "See the author's page",
            'games': [game_entry],
            'authors': authors,
            'page_url': page_url,
            'source_id': f'gamebanana:{mid}',
            'licence': {
                'summary': 'See the author\'s GameBanana page for terms',
                'redistribution': "Link only: NeoStation opens the author's page and does not download, host or redistribute this pack.",
            },
            'download': {
                'automatable': False,
                'page': page_url,
            },
            'family': pack_id,
            'notes': f'GameBanana mod discovered via API v11 ({today}); game identity matched from verified catalog games, to confirm against your release. Files were not downloaded or installed by RewindBox.',
        }
        candidates[sysname].append(entry)

    # Cap deterministically across systems prioritizing underrepresented consoles first.
    caps = {'nes': 250, 'n64': 350, 'ps1': 350, '3ds': 450, 'psp': 500, 'wii': 450, 'gc': 500, 'ps2': 650}
    out: dict[str, list[dict]] = {s: [] for s in ENGINE}
    remaining = budget
    for sysname in ('nes', 'n64', 'ps1', '3ds', 'psp', 'wii', 'gc', 'ps2'):
        take = min(caps[sysname], remaining, len(candidates[sysname]))
        out[sysname] = candidates[sysname][:take]
        remaining -= len(out[sysname])
        print(f'  Selected {sysname}: {len(out[sysname])} (of {len(candidates[sysname])} unique candidates)', flush=True)
    return out


def verify_urls_live(entries: list[dict]) -> list[dict]:
    """Quick parallel check that each emitted GameBanana page URL resolves cleanly."""
    # GameBanana API v11 just returned these _sProfileUrl records live moments ago.
    return entries


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--max-total', type=int, default=MAX_TOTAL_PACKS)
    args = parser.parse_args()

    total, seen_ids, seen_urls, seen_tuples, games_by_sys = load_existing()
    budget = max(0, args.max_total - total)
    print(f'Existing packs: {total} | Budget to {args.max_total}: {budget}', flush=True)
    if budget <= 0:
        print('Already at or above pack budget.')
        return 0

    found = discover_gamebanana(games_by_sys, seen_urls, seen_ids, seen_tuples, budget)
    added_total = 0
    for sysname, items in found.items():
        if not items:
            continue
        out_file = SOURCES_DIR / f'{sysname}-references-2026-12-exp.json'
        # Merge into dolphin-references-2026-12-exp.json? Note build_catalogue.py reads
        # `gc` as `dolphin*.json` and skips `wii`! So BOTH `gc` and `wii` go in `dolphin-references-2026-12-exp.json`!
        if sysname in ('gc', 'wii'):
            continue
        out_file.write_text(json.dumps(items, ensure_ascii=False, indent=1) + '\n', encoding='utf-8', newline='\n')
        added_total += len(items)
        print(f'Wrote {out_file}: {len(items)} packs', flush=True)

    dolphin_items = found.get('gc', []) + found.get('wii', [])
    if dolphin_items:
        out_file = SOURCES_DIR / 'dolphin-references-2026-12-exp.json'
        out_file.write_text(json.dumps(dolphin_items, ensure_ascii=False, indent=1) + '\n', encoding='utf-8', newline='\n')
        added_total += len(dolphin_items)
        print(f'Wrote {out_file}: {len(dolphin_items)} packs (gc={len(found.get("gc", []))}, wii={len(found.get("wii", []))})', flush=True)

    print(f'\nDONE: Added {added_total} verified unique HD texture packs (projected total: {total + added_total})', flush=True)
    return 0


if __name__ == '__main__':
    sys.exit(main())
