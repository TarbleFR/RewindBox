#!/usr/bin/env python3
"""Checks that a built RewindBox app ships a clean embedded HinokiCore.framework."""
from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'packages' / 'dolphin_internal_bridge' / 'ci'))

FRAMEWORK = 'Frameworks/HinokiCore.framework'
CORE = f'{FRAMEWORK}/HinokiCore'
SYSTEM_PREFIXES = ('/usr/lib/', '/System/Library/')


def dependencies(data: bytes) -> list[str]:
    from verify_ipa import macho
    return [item['path'] for item in macho(data)['dependencies']]


def check(app: Path) -> list[str]:
    failures: list[str] = []
    core = app / CORE
    if not core.is_file():
        return failures
    for dep in dependencies(core.read_bytes()):
        if not dep.startswith(SYSTEM_PREFIXES):
            failures.append(f'{CORE} loads non-system dependency {dep}')
    for req in (
        f'{FRAMEWORK}/Info.plist',
        f'{FRAMEWORK}/LICENSE.txt',
        f'{FRAMEWORK}/THIRD_PARTY_NOTICES.txt',
        f'{FRAMEWORK}/data/fonts/DejaVuSans.ttf',
        f'{FRAMEWORK}/data/fonts/DejaVu-notices.txt',
    ):
        if not (app / req).is_file():
            failures.append(f'{req} missing from app bundle')
    for req_dir in (f'{FRAMEWORK}/data', f'{FRAMEWORK}/icons', f'{FRAMEWORK}/shaders-builtin'):
        if not (app / req_dir).is_dir():
            failures.append(f'{req_dir}/ missing from app bundle')
    return failures


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        print(__doc__)
        return 2
    app = Path(argv[0])
    failures = check(app)
    if failures:
        print('HinokiCore app check: REFUSED\n- ' + '\n- '.join(failures))
        return 1
    print(
        'HinokiCore app check: OK (native Metal + MoltenVK fallback, system frameworks only)'
        if (app / CORE).is_file()
        else 'HinokiCore app check: OK (engine not bundled in this app)'
    )
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
