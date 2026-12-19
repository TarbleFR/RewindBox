#!/usr/bin/env python3
"""Checks that a built RewindBox app ships a clean native Metal 4 DesmumeMetalCore.framework.

Verifies when Frameworks/DesmumeMetalCore.framework is embedded:
  - DesmumeMetalCore depends exclusively on Apple system frameworks (zero OpenGL/Vulkan/MoltenVK/Libretro)
  - default.metallib has a valid MTLB header
  - LICENSE.txt and Info.plist are bundled inside DesmumeMetalCore.framework
An app without DesmumeMetalCore passes unchanged.
Usage: check_app.py <Runner.app>
"""
from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'packages' / 'dolphin_internal_bridge' / 'ci'))

FRAMEWORK = 'Frameworks/DesmumeMetalCore.framework'
CORE = f'{FRAMEWORK}/DesmumeMetalCore'
METALLIB = f'{FRAMEWORK}/default.metallib'
SYSTEM_PREFIXES = ('/usr/lib/', '/System/Library/')
FORBIDDEN = ('moltenvk', 'vulkan', 'opengles', 'opengl', 'libretro')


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
        lower = dep.lower()
        for tok in FORBIDDEN:
            if tok in lower:
                failures.append(f'{CORE} must never depend on {tok} ({dep})')
    ml = app / METALLIB
    if not ml.is_file() or ml.read_bytes()[:4] != b'MTLB':
        failures.append(f'{METALLIB} is missing or not a valid MTLB metallib')
    for req in (f'{FRAMEWORK}/Info.plist', f'{FRAMEWORK}/LICENSE.txt'):
        if not (app / req).is_file():
            failures.append(f'{req} missing from app bundle')
    return failures


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        print(__doc__)
        return 2
    app = Path(argv[0])
    failures = check(app)
    if failures:
        print('DesmumeMetalCore app check: REFUSED\n- ' + '\n- '.join(failures))
        return 1
    print(
        'DesmumeMetalCore app check: OK (native Metal 4, system frameworks only, valid default.metallib)'
        if (app / CORE).is_file()
        else 'DesmumeMetalCore app check: OK (engine not bundled in this app)'
    )
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
