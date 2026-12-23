#!/usr/bin/env python3
"""Sync and strictly verify the Switch 2 PSO recipe catalog from seedds/nxnative (MIT).

Only pure metadata/recipe lines (R/M/C/S rows and comments) are accepted; no shaders,
binaries, or console game data exist in this catalog.

Usage:
    python3 build-utils/s2arm/sync_nxnative_pso_catalog.py [--commit <sha>]
    python3 build-utils/s2arm/sync_nxnative_pso_catalog.py --verify
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import datetime as dt
import gzip
import hashlib
import json
from pathlib import Path
import re
import struct
import subprocess
import sys
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
CATALOG_DIR = ROOT / 'native/s2arm/pso_catalog'
GAMES_DIR = CATALOG_DIR / 'games'
INDEX_PATH = CATALOG_DIR / 'index.json'
ASSET_INDEX_PATH = ROOT / 'assets/data/s2arm_pso_catalog_index.json'
LICENSE_PATH = CATALOG_DIR / 'LICENSE'

REPO = 'seedds/nxnative'
BASE_URL = 'https://raw.githubusercontent.com/TarbleFR/RewindBox/Claude/native/s2arm/pso_catalog/games'

RE_GID = re.compile(r'^0400[0-9A-F]{12}$')
RE_STAGE_KEY = re.compile(r'^[0-9a-f]{16}_b$')
RE_VS_KEY = re.compile(r'^[0-9a-f]{16}(?:_b|_bgv)$')
RE_HEX16 = re.compile(r'^[0-9a-f]{16}$')
RE_HEX = re.compile(r'^[0-9a-f]+$')
VALID_SKEY_HEX_LENS = frozenset((864, 880, 1008, 1024))


def _check_skey_compat(hx: str) -> bool:
    if len(hx) not in VALID_SKEY_HEX_LENS or not RE_HEX.fullmatch(hx):
        raise ValueError(f'invalid pso_skey hex length={len(hx)}')
    raw = bytes.fromhex(hx)
    vs = raw[0:24].split(b'\0', 1)[0].decode('ascii', 'strict')
    if not RE_VS_KEY.fullmatch(vs):
        raise ValueError(f'invalid vs stage key {vs!r}')
    fs_raw = raw[24:48].split(b'\0', 1)[0]
    if fs_raw:
        fs = fs_raw.decode('ascii', 'strict')
        if not RE_STAGE_KEY.fullmatch(fs):
            raise ValueError(f'invalid fs stage key {fs!r}')
    fz = raw[51]
    a2c = struct.unpack_from('<I', raw, 88 + 68)[0]
    atest = struct.unpack_from('<I', raw, 432)[0] if len(raw) >= 436 else 0
    logic = struct.unpack_from('<I', raw, 436)[0] if len(raw) >= 440 else 0
    attr_hi = raw[440:504] if len(raw) >= 504 else b''
    return fz == 0 and a2c <= 1 and atest == 0 and logic == 0 and not any(attr_hi) and vs.endswith(('_b', '_bgv'))


def _extract_stages(hx: str) -> tuple[str, str]:
    raw = bytes.fromhex(hx)
    vs = raw[0:24].split(b'\0', 1)[0].decode('ascii', 'strict')
    fs = raw[24:48].split(b'\0', 1)[0].decode('ascii', 'strict')
    return vs, fs


def validate_manifest_gz(gz_bytes: bytes) -> dict[str, int]:
    raw_bytes = gzip.decompress(gz_bytes)
    text = raw_bytes.decode('utf-8', 'strict')
    rows_r = rows_m = rows_c = rows_s = rows_g = compat_rows = 0
    stages: set[str] = set()
    for lineno, line in enumerate(text.splitlines(), 1):
        if not line or line.startswith('#'):
            continue
        cols = line.split('\t')
        kind = cols[0]
        if kind == 'R':
            if len(cols) != 2:
                raise ValueError(f'line {lineno}: invalid R column count {len(cols)}')
            compat = _check_skey_compat(cols[1])
            vs, fs = _extract_stages(cols[1])
            stages.add(vs[:16])
            if fs:
                stages.add(fs[:16])
            rows_r += 1
            if compat:
                compat_rows += 1
        elif kind == 'M':
            if len(cols) != 3:
                raise ValueError(f'line {lineno}: invalid M column count {len(cols)}')
            if cols[1] != '-':
                if not RE_STAGE_KEY.fullmatch(cols[1]):
                    raise ValueError(f'line {lineno}: invalid M task key {cols[1]!r}')
                stages.add(cols[1][:16])
            compat = _check_skey_compat(cols[2])
            vs, fs = _extract_stages(cols[2])
            stages.add(vs[:16])
            if fs:
                stages.add(fs[:16])
            rows_m += 1
            if compat:
                compat_rows += 1
        elif kind == 'C':
            if len(cols) != 2 or not RE_STAGE_KEY.fullmatch(cols[1]):
                raise ValueError(f'line {lineno}: invalid C row')
            stages.add(cols[1][:16])
            rows_c += 1
            compat_rows += 1
        elif kind == 'S':
            if len(cols) != 3 or not RE_STAGE_KEY.fullmatch(cols[1]) or cols[2] not in ('0', '1', '2', '3', '4', '5'):
                raise ValueError(f'line {lineno}: invalid S row')
            stages.add(cols[1][:16])
            rows_s += 1
        elif kind == 'G':
            if len(cols) != 3 or not RE_HEX16.fullmatch(cols[1]) or not RE_HEX16.fullmatch(cols[2]):
                raise ValueError(f'line {lineno}: invalid G row')
            rows_g += 1
        else:
            raise ValueError(f'line {lineno}: unsupported record type {kind!r}')
    return {
        'gzBytes': len(gz_bytes),
        'rawBytes': len(raw_bytes),
        'rowsR': rows_r,
        'rowsM': rows_m,
        'rowsC': rows_c,
        'rowsS': rows_s,
        'rowsG': rows_g,
        'compatRows': compat_rows,
        'uniqueStages': len(stages),
    }


def _gh_api(endpoint: str) -> dict:
    proc = subprocess.run(['gh', 'api', endpoint], capture_output=True, text=True, check=True)
    return json.loads(proc.stdout)


def _fetch_url(url: str) -> bytes:
    req = urllib.request.Request(url, headers={'User-Agent': 'RewindBox-CatalogSync/1.0'})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.read()


def sync_catalog(commit: str | None) -> int:
    if not commit:
        commit = _gh_api(f'repos/{REPO}/commits/main')['sha']
    if not re.fullmatch(r'[0-9a-f]{40}', commit):
        raise SystemExit(f'Invalid commit SHA: {commit!r}')

    CATALOG_DIR.mkdir(parents=True, exist_ok=True)
    GAMES_DIR.mkdir(parents=True, exist_ok=True)

    license_bytes = _fetch_url(f'https://raw.githubusercontent.com/{REPO}/{commit}/LICENSE')
    license_text = license_bytes.decode('utf-8', 'strict')
    if 'MIT License' not in license_text or 'seedds' not in license_text:
        raise SystemExit('Unexpected LICENSE content from upstream')
    LICENSE_PATH.write_bytes(license_text.replace('\r\n', '\n').encode('utf-8'))

    tree = _gh_api(f'repos/{REPO}/git/trees/{commit}?recursive=1')['tree']
    targets: list[str] = []
    for item in tree:
        path = item.get('path', '')
        parts = path.split('/')
        if len(parts) == 4 and parts[0] == 'dm' and parts[1] == 'games' and parts[3] == 'pso_manifest.tsv.gz':
            gid = parts[2].upper()
            if RE_GID.fullmatch(gid):
                targets.append(gid)
    targets.sort()
    if not targets:
        raise SystemExit('No Switch 2 manifests found in upstream tree')

    print(f'Syncing {len(targets)} Switch 2 PSO manifests from {REPO}@{commit[:12]}...')
    games: dict[str, dict[str, object]] = {}

    def download_one(gid: str) -> tuple[str, dict[str, object]]:
        url = f'https://raw.githubusercontent.com/{REPO}/{commit}/dm/games/{gid}/pso_manifest.tsv.gz'
        gz = _fetch_url(url)
        stats = validate_manifest_gz(gz)
        sha = hashlib.sha256(gz).hexdigest()
        dest_dir = GAMES_DIR / gid
        dest_dir.mkdir(parents=True, exist_ok=True)
        (dest_dir / 'pso_manifest.tsv.gz').write_bytes(gz)
        return gid, {
            'file': f'{gid}/pso_manifest.tsv.gz',
            'gzSha256': sha,
            **stats,
        }

    with ThreadPoolExecutor(max_workers=8) as pool:
        futs = {pool.submit(download_one, gid): gid for gid in targets}
        for fut in as_completed(futs):
            gid, info = fut.result()
            games[gid] = info

    games_sorted = {k: games[k] for k in sorted(games)}
    index = {
        'schema': 1,
        'source': {
            'repo': REPO,
            'license': 'MIT',
            'commit': commit,
            'syncedUtc': dt.datetime.now(dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        },
        'baseUrl': BASE_URL,
        'upstreamFallbackUrl': f'https://raw.githubusercontent.com/{REPO}/{commit}/dm/games',
        'count': len(games_sorted),
        'totalGzBytes': sum(int(v['gzBytes']) for v in games_sorted.values()),
        'totalRawBytes': sum(int(v['rawBytes']) for v in games_sorted.values()),
        'games': games_sorted,
    }
    encoded = (json.dumps(index, indent=2, ensure_ascii=False) + '\n').encode('utf-8')
    INDEX_PATH.write_bytes(encoded)
    ASSET_INDEX_PATH.parent.mkdir(parents=True, exist_ok=True)
    ASSET_INDEX_PATH.write_bytes(encoded)
    print(f'Synced {len(games_sorted)} titles ({index["totalGzBytes"]} B gz, {index["totalRawBytes"]} B raw)')
    return 0


def verify_catalog() -> int:
    if not LICENSE_PATH.is_file():
        raise SystemExit(f'Missing MIT license file: {LICENSE_PATH}')
    lic = LICENSE_PATH.read_text(encoding='utf-8')
    if 'MIT License' not in lic or 'seedds' not in lic:
        raise SystemExit('LICENSE does not contain MIT / seedds attribution')
    if not INDEX_PATH.is_file() or not ASSET_INDEX_PATH.is_file():
        raise SystemExit('Missing index.json or bundled asset index')
    idx_bytes = INDEX_PATH.read_bytes()
    asset_bytes = ASSET_INDEX_PATH.read_bytes()
    if idx_bytes != asset_bytes:
        raise SystemExit('assets/data/s2arm_pso_catalog_index.json differs from native/s2arm/pso_catalog/index.json')
    if b'\r' in idx_bytes:
        raise SystemExit('CR byte found in index.json')

    index = json.loads(idx_bytes.decode('utf-8'))
    if index.get('schema') != 1:
        raise SystemExit(f'Unsupported schema: {index.get("schema")}')
    games = index.get('games')
    if not isinstance(games, dict) or not games or len(games) != index.get('count'):
        raise SystemExit('Invalid games map or count')

    for gid, meta in games.items():
        if not RE_GID.fullmatch(gid):
            raise SystemExit(f'Invalid Switch 2 gid: {gid}')
        gz_path = GAMES_DIR / meta['file']
        if not gz_path.is_file():
            raise SystemExit(f'Missing catalog file: {gz_path}')
        gz_bytes = gz_path.read_bytes()
        sha = hashlib.sha256(gz_bytes).hexdigest()
        if sha != meta['gzSha256']:
            raise SystemExit(f'{gid}: sha256 mismatch ({sha} != {meta["gzSha256"]})')
        stats = validate_manifest_gz(gz_bytes)
        for k, v in stats.items():
            if meta.get(k) != v:
                raise SystemExit(f'{gid}: stat mismatch for {k}: {v} != {meta.get(k)}')

    print(f'verify OK: {len(games)} Switch 2 titles verified ({index["totalGzBytes"]} B gz)')
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--commit', help='Upstream seedds/nxnative commit SHA')
    ap.add_argument('--verify', action='store_true', help='Verify local catalog offline')
    args = ap.parse_args()
    if args.verify:
        return verify_catalog()
    return sync_catalog(args.commit)


if __name__ == '__main__':
    raise SystemExit(main())
