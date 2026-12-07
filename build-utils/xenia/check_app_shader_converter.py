#!/usr/bin/env python3
"""Checks that a built RewindBox app ships and loads no Metal Shader Converter.

Since XeniOS 2.3.5 (build-utils/xenia/source.json) XeniaCore compiles its
shaders with spirv2air: it does not load Apple's runtime
(@rpath/libmetalirconverter.dylib) and the app ships none. Refused: any file
of the app named libmetalirconverter*, and any image of the app, XeniaCore
included, that loads one. The Cores up to XeniOS 2.3.2 needed it; the
deliveries up to IPA 896 shipped it beside them under agreement EA1844
(assets/legal/metal-shader-converter/), checked by the earlier version of
this script at their source commit.
An app without the XeniOS engine passes unchanged.
Usage: check_app_shader_converter.py <Runner.app>
"""
from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'packages' / 'dolphin_internal_bridge' / 'ci'))

RUNTIME = 'Frameworks/libmetalirconverter.dylib'
CORE = 'Frameworks/XeniaCore.framework/XeniaCore'
DEPENDENCY = '@rpath/libmetalirconverter.dylib'
NAME = 'libmetalirconverter'
MACHO = (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf')


def dependencies(data: bytes) -> list[str]:
    from verify_ipa import macho
    return [item['path'] for item in macho(data)['dependencies']]


def check(app: Path) -> list[str]:
    failures = []
    core = app / CORE
    # XeniaCore is always read: an image the parser refuses is not passed over.
    if core.is_file() and any(NAME in item for item in dependencies(core.read_bytes())):
        failures.append(f'{CORE} loads the shader converter: the XeniOS 2.3.5 Core does not')
    for path in sorted(app.rglob('*')):
        if not path.is_file() or path.is_symlink() or path == core:
            continue
        relative = path.relative_to(app)
        if path.name.startswith(NAME):
            failures.append(f'{relative}: the app ships no shader converter since the XeniOS 2.3.5 Core')
            continue
        with path.open('rb') as handle:
            if handle.read(4) not in MACHO:
                continue
        try:
            loaded = dependencies(path.read_bytes())
        except Exception:  # not an image the parser reads (object files, resources)
            continue
        if any(NAME in item for item in loaded):
            failures.append(f'{relative} loads the shader converter')
    return failures


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        print(__doc__)
        return 2
    app = Path(argv[0])
    failures = check(app)
    if failures:
        print('Shader converter use: REFUSED\n- ' + '\n- '.join(failures))
        return 1
    print('Shader converter use: OK (none shipped or loaded)' if (app / CORE).exists()
          else 'Shader converter use: OK (no XeniOS engine in this app)')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
