#!/usr/bin/env python3
"""Build assets/data/libretro_skin_overlays.json from RetroArch overlay repositories.

The index lists pinned RetroArch touch overlays for RewindBox's unified skin
catalogs. Nothing is bundled but this index: on the iPhone RewindBox reads an
overlay's .cfg, converts it (lib/services/libretro_overlay_converter.dart),
lets the native compatibility filter judge it, and downloads the listed images
only when the user installs it.

Pinned sources:
- libretro-overlays      libretro/common-overlays (CC BY 4.0)
- pocketarch             stunrelay/PocketArch (MIT)
- libretro-clean-outline libretro/common-overlays clean-outline & 19.5x9 (CC BY 4.0)
- oshanotter-overlays    Oshanotter/RetroArch-Overlays (MIT)
- slatepad               atomicink/SlatePad (MIT)
- retropie-ia-overlays   etheling/retropie-ia-overlays (CC0-1.0)
- lemuroid-overlays      RadhiFadlillah/retroarch-lemuroid-overlay (CC BY 4.0)
- gtaforever-overlays    gtaforever00/retroarch-overlays (GPL-3.0)

Usage:
  build_skin_overlay_catalog.py COMMON_OVERLAYS_CLONE POCKETARCH_CLONE OUTPUT
      [--clean-outline-clone DIR]
      [--oshanotter-clone DIR]
      [--slatepad-clone DIR]
      [--retropie-ia-clone DIR]
      [--lemuroid-clone DIR]
      [--gtaforever-clone DIR]
      [--preserve-existing]
      [--attribution-only]
"""
import argparse
import hashlib
import json
import posixpath
import re
import subprocess
import sys
from pathlib import Path

SOURCES = {
    'libretro-overlays': {
        'name': 'Libretro common-overlays',
        'repository': 'libretro/common-overlays',
        'commit': '42c21b99889468a8e77fd7f002229ec16e2f9fa2',
        'license': 'CC BY 4.0',
        'license_uri': 'https://creativecommons.org/licenses/by/4.0/',
        'author': 'libretro contributors',
        'url': 'https://github.com/libretro/common-overlays',
    },
    'pocketarch': {
        'name': 'PocketArch',
        'repository': 'stunrelay/PocketArch',
        'commit': '33dc23be7ea5938956bbe686c1c9494ef5628e30',
        'license': 'MIT',
        'license_uri': 'https://opensource.org/license/mit/',
        'author': 'stunrelay',
        'url': 'https://github.com/stunrelay/PocketArch',
    },
    'libretro-clean-outline': {
        'name': 'Libretro Clean Outline',
        'repository': 'libretro/common-overlays',
        'commit': 'd57cf07471b513557551e40e220d163847679464',
        'license': 'CC BY 4.0',
        'license_uri': 'https://creativecommons.org/licenses/by/4.0/',
        'author': 'libretro contributors',
        'url': 'https://github.com/libretro/common-overlays',
    },
    'oshanotter-overlays': {
        'name': 'Oshanotter Overlays',
        'repository': 'Oshanotter/RetroArch-Overlays',
        'commit': '851e69c5dec2f6138223413a2f5587146eb40aea',
        'license': 'MIT',
        'license_uri': 'https://opensource.org/license/mit/',
        'author': 'Oshanotter',
        'url': 'https://github.com/Oshanotter/RetroArch-Overlays',
    },
    'slatepad': {
        'name': 'SlatePad',
        'repository': 'atomicink/SlatePad',
        'commit': '66797baae4368e3b76d68165d29598296bb465bb',
        'license': 'MIT',
        'license_uri': 'https://opensource.org/license/mit/',
        'author': 'atomicink',
        'url': 'https://github.com/atomicink/SlatePad',
    },
    'retropie-ia-overlays': {
        'name': 'RetroPie Interactive Overlays',
        'repository': 'etheling/retropie-ia-overlays',
        'commit': 'e3d7f8717192e2c087db847085c94d839b32b7a7',
        'license': 'CC0-1.0',
        'license_uri': 'https://creativecommons.org/publicdomain/zero/1.0/',
        'author': 'etheling',
        'url': 'https://github.com/etheling/retropie-ia-overlays',
    },
    'lemuroid-overlays': {
        'name': 'Lemuroid RetroArch Overlays',
        'repository': 'RadhiFadlillah/retroarch-lemuroid-overlay',
        'commit': 'ca6c96755c87399434c9a645ff3119ae8594845e',
        'license': 'CC BY 4.0',
        'license_uri': 'https://creativecommons.org/licenses/by/4.0/',
        'author': 'RadhiFadlillah',
        'url': 'https://github.com/RadhiFadlillah/retroarch-lemuroid-overlay',
    },
    'gtaforever-overlays': {
        'name': 'gtaforever00 RetroArch Overlays',
        'repository': 'gtaforever00/retroarch-overlays',
        'commit': '387b9001c359a2ecac3a8ec6f368c48649448df9',
        'license': 'GPL-3.0',
        'license_uri': 'https://www.gnu.org/licenses/gpl-3.0.html',
        'author': 'gtaforever00',
        'url': 'https://github.com/gtaforever00/retroarch-overlays',
    },
}

RETROPAD_CONSOLES = ['nes', 'snes', 'gb', 'gbc', 'gba', 'md', 'sms', 'gg', 'psx', 'arcade']
ALL_RETROPAD_CONSOLES = [
    'nes', 'snes', 'gb', 'gbc', 'gba', 'md', 'mcd', '32x', 'sms', 'gg', 'sg1000',
    'arcade', 'psx', 'psp',
    'pce', 'tg16', 'pccd', 'tgcd', 'ws', 'wsc', 'ngp', 'ngpc', 'lynx', 'vb',
    '2600', '7800', '5200', 'cv', 'mini', 'gw', 'duck', 'wsv', 'ard', 'wasm4',
    'uze', 'chf', 'intv', 'mo2', 'pcfx',
]
GENESIS = ['md', 'mcd', '32x']
PCE_ALL = ['pce', 'tg16', 'pccd', 'tgcd']
PCE_CD = ['pccd', 'tgcd']
WONDERSWAN = ['ws', 'wsc']
NEOGEO_POCKET = ['ngp', 'ngpc']

# common-overlays gamepad folders (and file names in flat/, lite/).
FOLDER_CONSOLES = {
    'gba': ['gba'], 'gba-grey': ['gba'], 'gba_easy_touch': ['gba'], 'gba_landscape_6x': ['gba'],
    'gba-anim_landscape': ['gba'], 'gameboy': ['gb', 'gbc'], 'gb_anim_portrait': ['gb', 'gbc'],
    'gb-portrait': ['gb', 'gbc'], 'nes': ['nes'], 'nes-small': ['nes'], 'snes': ['snes'], 'n64': ['n64'],
    'psx': ['psx'], 'dual-shock': ['psx'], 'box-psx': ['psx'], 'psx-dark': ['psx'], 'n64-dark': ['n64'],
    'genesis': GENESIS, 'arcade': ['arcade'], 'arcade-minimal': ['arcade'], 'arcade-anim': ['arcade'],
    'neo-ds-portrait': ['nds'], 'retropad': RETROPAD_CONSOLES, 'neo-retropad': RETROPAD_CONSOLES,
    'rgpad': RETROPAD_CONSOLES, 'quadpad': RETROPAD_CONSOLES, 'Piixel-Gamepads': RETROPAD_CONSOLES,
    '720-med': RETROPAD_CONSOLES, 'example': RETROPAD_CONSOLES, 'old': RETROPAD_CONSOLES,
}
FILE_CONSOLES = [
    (re.compile(r'gba|game ?boy advance', re.I), ['gba']),
    (re.compile(r'gb_gbc', re.I), ['gb', 'gbc']),
    (re.compile(r'game ?boy color|gbc', re.I), ['gbc']),
    (re.compile(r'game ?boy|gameboy|\bgb\b', re.I), ['gb', 'gbc']),
    (re.compile(r'super nintendo|satellaview|sufami turbo|snes|sfc', re.I), ['snes']),
    (re.compile(r'nintendo entertainment|famicom disk|\bnes\b|\bfds\b', re.I), ['nes']),
    (re.compile(r'nintendo ?64(?!dd)|\bn64\b', re.I), ['n64']),
    (re.compile(r'nintendo ds(?!i)|\bnds\b|\bds\b', re.I), ['nds']),
    (re.compile(r'nintendo 3ds|3ds', re.I), ['3ds']),
    (re.compile(r'playstation portable|\bpsp\b', re.I), ['psp']),
    (re.compile(r'dualshock|psx_frameadvance|sony - playstation\.cfg|\bpsx\b|\bps1\b|playstation(?! [234])(?! portable)', re.I), ['psx']),
    (re.compile(r'mega drive|genesis|mega-cd|sega cd|32x', re.I), GENESIS),
    (re.compile(r'sms_gg', re.I), ['sms', 'gg']),
    (re.compile(r'master system|mark iii|\bsms\b', re.I), ['sms']),
    (re.compile(r'game gear', re.I), ['gg']),
    (re.compile(r'sg-1000', re.I), ['sg1000']),
    (re.compile(r'pc engine cd|turbografx-cd', re.I), PCE_CD),
    (re.compile(r'pc engine|turbografx|\bpce\b', re.I), PCE_ALL),
    (re.compile(r'pc-?fx', re.I), ['pcfx']),
    (re.compile(r'wonderswan color', re.I), ['wsc']),
    (re.compile(r'wonderswan|\bws\b', re.I), WONDERSWAN),
    (re.compile(r'neo ?geo pocket color|\bngpc\b', re.I), ['ngpc']),
    (re.compile(r'neo ?geo pocket|\bngp\b', re.I), NEOGEO_POCKET),
    (re.compile(r'atari ?-? ?lynx|\blynx\b', re.I), ['lynx']),
    (re.compile(r'virtual ?boy', re.I), ['vb']),
    (re.compile(r'atari ?-? ?2600', re.I), ['2600']),
    (re.compile(r'atari ?-? ?7800', re.I), ['7800']),
    (re.compile(r'atari ?-? ?5200', re.I), ['5200']),
    (re.compile(r'pok[eé]mon ?mini|pokemini', re.I), ['mini']),
    (re.compile(r'fbneo|mame|arcade|cps|neo ?geo(?! pocket)(?! cd)', re.I), ['arcade']),
    (re.compile(r'one-handed', re.I), ['gb', 'gbc', 'gba', 'nes', 'snes']),
    (re.compile(r'retropad', re.I), ALL_RETROPAD_CONSOLES),
]
POCKETARCH_SYSTEMS = {
    'GB': ['gb'], 'GBC': ['gbc'], 'GBA': ['gba'], 'NES': ['nes'], 'SNES': ['snes'], 'N64': ['n64'],
    'NDS': ['nds'], 'PSX': ['psx'], 'PSP': ['psp'], 'GENESIS': GENESIS, 'Universal': RETROPAD_CONSOLES,
}
IMAGE = re.compile(r'^\s*(overlay\d+(?:_desc\d+)?_overlay)\s*=\s*"?([^"\n#]+?)"?\s*(?:#.*)?$', re.M)


def git(repo, *args):
    return subprocess.run(['git', '-C', str(repo), '-c', 'gc.auto=0', *args], check=True, capture_output=True,
                          text=True).stdout


def read_repo_text(repo, commit, rel_path):
    disk = repo / rel_path
    if disk.is_file():
        return disk.read_text(encoding='utf-8', errors='replace')
    return subprocess.run(
        ['git', '-C', str(repo), 'show', f'{commit}:{rel_path}'],
        check=True, capture_output=True,
    ).stdout.decode('utf-8', errors='replace')


def entry_id(source, cfg_path):
    prefix = {
        'libretro-overlays': 'li',
        'pocketarch': 'po',
        'libretro-clean-outline': 'co',
        'oshanotter-overlays': 'os',
        'slatepad': 'sp',
        'retropie-ia-overlays': 'ia',
        'lemuroid-overlays': 'lm',
        'gtaforever-overlays': 'gt',
    }.get(source, source[:2])
    return prefix + '-' + hashlib.sha256(f'{source}:{cfg_path}'.encode()).hexdigest()[:12]


def attribution(text, cfg_path, tree):
    """Retain supplied header credits and ancestor notices; do not invent authors."""
    header = []
    for line in text.splitlines():
        if line.lstrip().startswith('#'):
            header.append(line)
        elif line.strip():
            break
    result = {}
    if header:
        result['original_header'] = '\n'.join(header)
        for line in header:
            match = re.search(r'\b(?:by|author\s*:)\s+(.+)', line, re.I)
            if match:
                result['author'] = match.group(1).strip().rstrip('#').strip()
                break
    ancestors = {'.'}
    parent = Path(cfg_path).parent
    ancestors.update(p.as_posix() for p in (parent, *parent.parents))
    result['notice_files'] = sorted(
        p for p in tree
        if (posixpath.dirname(p) in ancestors or (not posixpath.dirname(p) and '.' in ancestors))
        and re.fullmatch(r'(?:readme|copying|licen[sc]e|notice|authors|credits)(?:[._-].*)?', posixpath.basename(p), re.I)
    )
    return result


def parse_cfg_map(text):
    values = {}
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith('#') or '=' not in line:
            continue
        key, value = line.split('=', 1)
        key, value = key.strip(), value.strip()
        if value.startswith('"'):
            end = value.find('"', 1)
            value = value[1:end] if end > 0 else value[1:]
        elif '#' in value:
            value = value.split('#', 1)[0].strip()
        values[key] = value
    return values


def images(text, cfg_path, tree):
    base = posixpath.dirname(cfg_path)
    found = []
    for _, value in IMAGE.findall(text):
        resolved = posixpath.normpath(posixpath.join(base, value.strip()))
        if resolved in tree and resolved not in found and resolved.lower().endswith(('.png', '.jpg', '.jpeg')):
            found.append(resolved)
    return found


def is_convertible_touch_overlay(text, cfg_path, tree):
    """Mirror LibretroOverlayConverter's strict page/image/control checks for new additions."""
    if '#include' in text or len(text) > 1024 * 1024:
        return False
    conf = parse_cfg_map(text)
    raw_count = conf.get('overlays', '')
    if not raw_count.isdigit():
        return False
    count = int(raw_count)
    if count <= 0 or count > 64:
        return False
    pages = []
    for i in range(count):
        name = conf.get(f'overlay{i}_name', '')
        low = name.lower()
        aux = any(word in low for word in ('pause', 'menu', 'hide', 'hidden', 'collapsed'))
        fs = conf.get(f'overlay{i}_full_screen', 'false').lower() == 'true'
        nm = conf.get(f'overlay{i}_normalized', 'false').lower() == 'true'
        asp_raw = conf.get(f'overlay{i}_aspect_ratio') or conf.get('aspect_ratio') or ''
        try:
            asp = float(asp_raw) if asp_raw else None
        except ValueError:
            asp = None
        descs_raw = conf.get(f'overlay{i}_descs', '0')
        descs = int(descs_raw) if descs_raw.isdigit() else 0
        pages.append((i, name, aux, fs, nm, asp, descs))
    usable = [p for p in pages if not p[2]]
    picked = {}
    for ori in ('portrait', 'landscape'):
        found = next((p for p in usable if ori in p[1].lower()), None)
        if not found:
            other = 'landscape' if ori == 'portrait' else 'portrait'
            found = next(
                (p for p in usable if other not in p[1].lower() and p[5] is not None
                 and ((ori == 'portrait' and p[5] < 1) or (ori == 'landscape' and p[5] >= 1))),
                None,
            )
        if found:
            picked[ori] = found
    if not picked and usable:
        picked['portrait' if 'portrait' in cfg_path.lower() else 'landscape'] = usable[0]
    if not picked:
        return False
    base = posixpath.dirname(cfg_path)
    valid_pages = 0
    for idx, _, _, fs, nm, _, descs in picked.values():
        if not (fs and nm) or descs <= 0 or descs > 256:
            return False
        controls = 0
        for d in range(descs):
            key = f'overlay{idx}_desc{d}'
            raw = conf.get(key)
            if not raw or conf.get(f'{key}_normalized', '').lower() == 'false':
                return False
            parts = [part.strip() for part in raw.split(',')]
            if len(parts) < 6 or parts[3] not in ('rect', 'radial'):
                return False
            names = [n.strip().lower() for n in parts[0].split('|') if n.strip()]
            if not (len(names) == 1 and names[0] in ('nul', 'null')):
                controls += 1
            img = conf.get(f'{key}_overlay')
            if img:
                resolved = posixpath.normpath(posixpath.join(base, img))
                if resolved not in tree or not resolved.lower().endswith(('.png', '.jpg', '.jpeg')):
                    return False
        bg = conf.get(f'overlay{idx}_overlay')
        if bg:
            resolved = posixpath.normpath(posixpath.join(base, bg))
            if resolved not in tree or not resolved.lower().endswith(('.png', '.jpg', '.jpeg')):
                return False
        if controls >= 4:
            valid_pages += 1
    return valid_pages > 0


def console_names(name):
    for pattern, consoles in FILE_CONSOLES:
        if pattern.search(name):
            return consoles
    return []


def classify_common(cfg_path):
    parts = cfg_path.split('/')
    top = parts[0]
    if top == 'keyboards':
        return [], 'SKIN_COMPAT_DESKTOP', None
    if top in ('borders', 'effects', 'wii', 'ctr'):
        return console_names(posixpath.basename(cfg_path)), 'SKIN_COMPAT_DECORATIVE', None
    if top == 'misc' and 'xperia' in cfg_path.lower():
        return [], 'SKIN_COMPAT_DEVICE_SPECIFIC', None
    device = 'ipad' if top == 'ipad' else 'iphone'
    folder = parts[1] if len(parts) > 2 else ''
    file_name = posixpath.splitext(parts[-1])[0]
    if folder in ('flat', 'lite', 'Named_Overlays') or not folder:
        consoles = console_names(file_name)
    else:
        consoles = FOLDER_CONSOLES.get(folder) or console_names(file_name)
    return consoles, None, device


def build_source_entries(source, repo, *, strict_convertible=False, skip_paths=()):
    commit = SOURCES[source]['commit']
    # Verify commit exists in clone (HEAD or fetched commit).
    resolved = git(repo, 'rev-parse', '--verify', f'{commit}^{{commit}}').strip()
    if resolved != commit:
        raise SystemExit(f'{repo} does not contain commit {commit}')
    tree = set(git(repo, 'ls-tree', '-r', '--name-only', commit).splitlines())
    entries = []
    for cfg_path in sorted(path for path in tree if path.endswith('.cfg')):
        if cfg_path in skip_paths:
            continue
        if source == 'pocketarch':
            parts = cfg_path.split('/')
            if 'Touch Overlays' not in parts[0] or len(parts) < 4 or parts[1] != 'Phone Taller (9x20)':
                continue
            consoles = POCKETARCH_SYSTEMS.get(parts[2], [])
            excluded, device = None, 'iphone'
            name = posixpath.splitext(parts[-1])[0].replace('_', ' ')
            if parts[0].startswith('Transparent') and 'transparent' not in name:
                name += ' transparent'
        elif source == 'libretro-overlays':
            consoles, excluded, device = classify_common(cfg_path)
            name = posixpath.splitext(posixpath.basename(cfg_path))[0].replace('_', ' ')
            folder = cfg_path.split('/')[1] if cfg_path.count('/') >= 2 else ''
            if folder and folder != 'Named_Overlays':
                name = f'{folder.replace("_", " ")} · {name}'
        elif source == 'libretro-clean-outline':
            if not cfg_path.startswith('gamepads/clean-outline/'):
                continue
            file_name = posixpath.splitext(posixpath.basename(cfg_path))[0]
            consoles = console_names(file_name)
            excluded, device = None, 'iphone'
            variant = '19.5:9' if '/19.5x9/' in cfg_path else 'standard'
            name = f'Clean Outline ({variant}) · {file_name.replace("_", " ")}'
        elif source == 'oshanotter-overlays':
            folder = cfg_path.split('/')[0] if '/' in cfg_path else ''
            file_name = posixpath.splitext(posixpath.basename(cfg_path))[0]
            consoles = ['gba'] if folder == 'gba_sp' else ['nds'] if folder == 'nds' else console_names(file_name)
            excluded, device = None, 'iphone'
            name = file_name.replace('_', ' ').title()
        elif source == 'slatepad':
            if not cfg_path.startswith('dist/'):
                continue
            file_name = posixpath.splitext(posixpath.basename(cfg_path))[0]
            consoles = ['gba'] if 'gba' in file_name.lower() else ALL_RETROPAD_CONSOLES
            excluded, device = None, 'iphone'
            name = file_name.replace('-', ' ')
        elif source == 'retropie-ia-overlays':
            file_name = posixpath.splitext(posixpath.basename(cfg_path))[0]
            consoles = console_names(file_name)
            excluded, device = None, 'iphone'
            name = f'Interactive · {file_name.removeprefix("ia-").replace("-", " ").upper()}'
        elif source == 'lemuroid-overlays':
            if not cfg_path.startswith('dist/'):
                continue
            file_name = posixpath.splitext(posixpath.basename(cfg_path))[0]
            consoles = console_names(file_name)
            excluded, device = None, 'iphone'
            name = f'Lemuroid · {file_name.replace("-", " ").upper()}'
        elif source == 'gtaforever-overlays':
            file_name = posixpath.splitext(posixpath.basename(cfg_path))[0]
            consoles = console_names(file_name)
            excluded, device = None, 'iphone'
            name = f'18.5:9 · {file_name.replace("-", " ").upper()}'
        else:
            continue

        if not consoles and excluded is None:
            continue
        if skip_paths and excluded is not None:
            continue
        text = read_repo_text(repo, commit, cfg_path)
        if strict_convertible and excluded is None:
            if not is_convertible_touch_overlay(text, cfg_path, tree):
                continue
        entry = {
            'id': entry_id(source, cfg_path),
            'source': source,
            'path': cfg_path,
            'name': name,
            'consoles': consoles,
            **attribution(text, cfg_path, tree),
        }
        if excluded:
            entry['excluded'] = excluded
        else:
            entry['device'] = device
            entry['files'] = images(text, cfg_path, tree)
        entries.append(entry)
    return entries


def build(common, pocketarch, *, extra_clones=None, preserve_existing=None):
    preserved = list(preserve_existing.get('entries', [])) if preserve_existing else []
    preserved_keys = {(e['source'], e['path']) for e in preserved}
    preserved_ids = {e['id'] for e in preserved}

    entries = list(preserved)
    active_sources = dict(preserve_existing.get('sources', {})) if preserve_existing else {}
    for source_id, desc in SOURCES.items():
        if source_id in ('libretro-overlays', 'pocketarch') or (extra_clones and source_id in extra_clones):
            active_sources[source_id] = desc

    repo_order = [
        ('libretro-overlays', common, True),
        ('pocketarch', pocketarch, False),
    ]
    if extra_clones:
        for source_id in (
            'libretro-clean-outline',
            'oshanotter-overlays',
            'slatepad',
            'retropie-ia-overlays',
            'lemuroid-overlays',
            'gtaforever-overlays',
        ):
            if source_id in extra_clones:
                repo_order.append((source_id, extra_clones[source_id], True))

    for source_id, repo_path, strict in repo_order:
        skip = {p for s, p in preserved_keys if s == source_id} if preserved else ()
        built = build_source_entries(source_id, repo_path, strict_convertible=strict, skip_paths=skip)
        if not preserved:
            entries.extend(built)
            continue
        for entry in built:
            if (entry['source'], entry['path']) in preserved_keys or entry['id'] in preserved_ids:
                continue
            if 'excluded' in entry:
                continue
            entries.append(entry)
            preserved_keys.add((entry['source'], entry['path']))
            preserved_ids.add(entry['id'])

    return {'version': 1, 'sources': active_sources, 'entries': entries}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('common', type=Path)
    parser.add_argument('pocketarch', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--clean-outline-clone', type=Path)
    parser.add_argument('--oshanotter-clone', type=Path)
    parser.add_argument('--slatepad-clone', type=Path)
    parser.add_argument('--retropie-ia-clone', type=Path)
    parser.add_argument('--lemuroid-clone', type=Path)
    parser.add_argument('--gtaforever-clone', type=Path)
    parser.add_argument('--preserve-existing', action='store_true',
                        help='Keep every existing entry verbatim and only append newly indexed playable overlays')
    parser.add_argument('--attribution-only', action='store_true')
    args = parser.parse_args()

    extra_clones = {}
    if args.clean_outline_clone:
        extra_clones['libretro-clean-outline'] = args.clean_outline_clone
    if args.oshanotter_clone:
        extra_clones['oshanotter-overlays'] = args.oshanotter_clone
    if args.slatepad_clone:
        extra_clones['slatepad'] = args.slatepad_clone
    if args.retropie_ia_clone:
        extra_clones['retropie-ia-overlays'] = args.retropie_ia_clone
    if args.lemuroid_clone:
        extra_clones['lemuroid-overlays'] = args.lemuroid_clone
    if args.gtaforever_clone:
        extra_clones['gtaforever-overlays'] = args.gtaforever_clone

    existing = json.loads(args.output.read_text(encoding='utf-8')) if args.output.exists() and (args.preserve_existing or args.attribution_only) else None
    catalog = build(
        args.common,
        args.pocketarch,
        extra_clones=extra_clones,
        preserve_existing=existing if args.preserve_existing else None,
    )
    if args.attribution_only:
        assert existing is not None
        by_id = {e['id']: e for e in catalog['entries']}
        for entry in existing['entries']:
            reviewed = by_id[entry['id']]
            assert entry['path'] == reviewed['path'] and entry['source'] == reviewed['source']
            for field in ('author', 'original_header', 'notice_files'):
                if field in reviewed:
                    entry[field] = reviewed[field]
        for source, description in catalog['sources'].items():
            if source in existing['sources']:
                assert existing['sources'][source]['commit'] == description['commit']
                existing['sources'][source]['license_uri'] = description['license_uri']
        catalog = existing

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(catalog, ensure_ascii=False, separators=(',', ':'), sort_keys=True) + '\n',
                           encoding='utf-8')
    kept = [entry for entry in catalog['entries'] if 'excluded' not in entry]
    print(f'{args.output}: {len(catalog["entries"])} overlays, {len(kept)} candidates, '
          f'{len(catalog["entries"]) - len(kept)} excluded by path')


if __name__ == '__main__':
    main()
