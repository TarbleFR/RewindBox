#!/usr/bin/env python3
"""Checks the built HinokiCore.framework, then copies it to dist/hinoki.

Enforces:
  - arm64 iPhoneOS dylib, minos 18.0.0, install name @rpath/HinokiCore.framework/HinokiCore
  - Apple system dependencies only (/usr/lib/, /System/Library/)
  - Exactly one exported symbol: _NeoHinoki_GetAPI (no _main)
  - Zero absolute runner build paths leaked in the binary
  - No Objective-C class name collision with packages/hinoki_internal_bridge/ios/Classes
  - Required resources & notices (Info.plist, LICENSE.txt, THIRD_PARTY_NOTICES.txt, data/, shaders-builtin/)
"""
from __future__ import annotations

import hashlib
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'build-utils' / 'xenia'))
import validate_shader_converter as macho  # noqa: E402

FORBIDDEN_PATHS = (b'/Users/runner/', b'/Users/builder/', b'/home/runner/')
SYSTEM_PREFIXES = ('/usr/lib/', '/System/Library/')


def run(*args: str) -> str:
    return subprocess.check_output(args, text=True)


def bridge_classes() -> set[str]:
    names: set[str] = set()
    classes_dir = ROOT / 'packages' / 'hinoki_internal_bridge' / 'ios' / 'Classes'
    if not classes_dir.is_dir():
        return names
    for path in classes_dir.glob('*.[hm]*'):
        text = path.read_text(encoding='utf-8', errors='replace')
        for match in re.finditer(r'@(?:interface|implementation)\s+([A-Za-z_]\w*)', text):
            names.add(match.group(1))
    return names


def defined_objc_classes(nm_output: str) -> set[str]:
    names: set[str] = set()
    for line in nm_output.splitlines():
        if '(undefined)' in line:
            continue
        match = re.search(r'_OBJC_CLASS_\$_([A-Za-z_]\w*)', line)
        if match:
            names.add(match.group(1))
    return names


def leaked_paths(data: bytes, limit: int = 20) -> list[str]:
    found: list[str] = []
    for needle in FORBIDDEN_PATHS:
        start = data.find(needle)
        while start != -1 and len(found) < limit:
            begin, end = start, start
            while begin > 0 and 0x20 <= data[begin - 1] < 0x7F:
                begin -= 1
            while end < len(data) and 0x20 <= data[end] < 0x7F:
                end += 1
            s = data[begin:end].decode('ascii', 'replace')
            if s not in found:
                found.append(s)
            start = data.find(needle, end)
    return found


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit('Usage: verify_core.py <ios-build-dir> <dist-dir>')
    build, dist = Path(sys.argv[1]), Path(sys.argv[2])
    candidates = [p for p in build.rglob('HinokiCore.framework') if (p / 'HinokiCore').is_file()]
    if len(candidates) != 1:
        raise SystemExit(f'Expected one HinokiCore.framework, found {candidates}')
    framework = candidates[0]
    binary = framework / 'HinokiCore'
    data = binary.read_bytes()

    failures: list[str] = []
    leaks = leaked_paths(data)
    if leaks:
        failures.append('Absolute build paths leaked: ' + '; '.join(leaks))

    facts = macho.parse(data)
    if facts['cpu'] != 'arm64' or facts['filetype'] != 'dylib':
        failures.append(f"not an arm64 dylib: {facts['cpu']} {facts['filetype']}")
    if facts['platform'] != 'IOS' or facts['minos'] != '18.0.0':
        failures.append(f"platform {facts['platform']} minos {facts['minos']} (IOS 18.0.0 expected)")
    if facts['install_name'] != '@rpath/HinokiCore.framework/HinokiCore':
        failures.append(f"install name {facts['install_name']}")
    foreign = [d for d in facts['dependencies'] if not d.startswith(SYSTEM_PREFIXES)]
    if foreign:
        failures.append(f'dependencies outside Apple system frameworks: {foreign}')
    exported = sorted(set(facts['exports']))
    if exported != ['_NeoHinoki_GetAPI']:
        failures.append(f'exports must be only _NeoHinoki_GetAPI, found {exported[:10]}')
    nm_g = run('xcrun', 'nm', '-gU', str(binary))
    if ' _main\n' in nm_g:
        failures.append('main() is exported')

    core_classes = defined_objc_classes(run('xcrun', 'nm', '-m', str(binary)))
    clash = sorted(core_classes & bridge_classes())
    if clash:
        failures.append(f'Objective-C class collision with bridge: {clash}')

    for req_file in (
        'Info.plist',
        'LICENSE.txt',
        'THIRD_PARTY_NOTICES.txt',
        'data/fonts/DejaVuSans.ttf',
        'data/fonts/DejaVu-notices.txt',
    ):
        if not (framework / req_file).is_file():
            failures.append(f'{req_file} missing from HinokiCore.framework')
    for req_dir in ('data', 'icons', 'shaders-builtin'):
        if not (framework / req_dir).is_dir():
            failures.append(f'{req_dir}/ missing from HinokiCore.framework')

    if failures:
        raise SystemExit('HinokiCore rejected:\n- ' + '\n- '.join(failures))

    dist.mkdir(parents=True, exist_ok=True)
    destination = dist / 'HinokiCore.framework'
    if destination.exists():
        shutil.rmtree(destination)
    shutil.copytree(framework, destination, symlinks=True)

    source_meta = json.loads((ROOT / 'build-utils' / 'hinoki' / 'source.json').read_text(encoding='utf-8'))
    report = {
        'framework': 'HinokiCore.framework',
        'release': source_meta['release'],
        'bytes': len(data),
        'sha256': hashlib.sha256(data).hexdigest(),
        'minos': facts['minos'],
        'sdk': facts['sdk'],
        'dependencies': facts['dependencies'],
        'exports': exported,
        'objc_classes': len(core_classes),
        'source': source_meta['revision'],
    }
    (dist / 'HinokiCore.json').write_text(json.dumps(report, indent=2) + '\n', encoding='utf-8')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
