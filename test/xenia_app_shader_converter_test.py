#!/usr/bin/env python3
"""build-utils/xenia/check_app_shader_converter.py on synthetic app bundles.

Each case builds a tiny Runner.app of synthetic Mach-O images (no Apple or
XeniOS bytes). Since XeniOS 2.3.5 the app ships and loads no Metal Shader
Converter. Plus a static check that no script or workflow rewrites the runtime
(EA1844 2.E), which the deliveries up to IPA 896 shipped.
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import re
import shutil
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


tool = load('check_app_shader_converter', ROOT / 'build-utils' / 'xenia' / 'check_app_shader_converter.py')
gen = load('xenia_shader_converter_validator_test', ROOT / 'test' / 'xenia_shader_converter_validator_test.py')


def image(*dependencies: str) -> bytes:
    return gen.dylib(dependencies=('/usr/lib/libSystem.B.dylib', *dependencies))


class AppShaderConverter(unittest.TestCase):
    def setUp(self) -> None:
        self.app = Path(tempfile.mkdtemp()) / 'Runner.app'
        (self.app / 'Frameworks').mkdir(parents=True)

    def tearDown(self) -> None:
        shutil.rmtree(self.app.parent)

    def write(self, relative: str, data: bytes) -> None:
        path = self.app / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    def engine(self) -> None:
        self.write(tool.CORE, image('/usr/lib/libc++.1.dylib'))
        self.write('Runner', image())

    def output(self) -> tuple[int, str]:
        stream = io.StringIO()
        with contextlib.redirect_stdout(stream):
            code = tool.main([str(self.app)])
        return code, stream.getvalue()

    def test_an_app_without_the_xenios_engine_is_unchanged(self) -> None:
        self.write('Runner', image())
        self.assertEqual(tool.check(self.app), [])
        self.assertEqual(self.output(), (0, 'Shader converter use: OK (no XeniOS engine in this app)\n'))

    def test_the_engine_without_a_converter_passes(self) -> None:
        self.engine()
        self.assertEqual(tool.check(self.app), [])
        self.assertEqual(self.output(), (0, 'Shader converter use: OK (none shipped or loaded)\n'))

    def test_a_core_that_loads_the_converter_is_refused(self) -> None:
        self.engine()
        self.write(tool.CORE, image(tool.DEPENDENCY))
        self.assertEqual(tool.check(self.app),
                         [f'{tool.CORE} loads the shader converter: the XeniOS 2.3.5 Core does not'])

    def test_a_shipped_runtime_is_refused_with_or_without_the_engine(self) -> None:
        self.engine()
        self.write(tool.RUNTIME, gen.ShaderConverterValidator.signed_image())
        self.assertEqual(tool.check(self.app),
                         [f'{tool.RUNTIME}: the app ships no shader converter since the XeniOS 2.3.5 Core'])
        (self.app / tool.CORE).unlink()
        self.assertEqual(len(tool.check(self.app)), 1)
        code, text = self.output()
        self.assertEqual(code, 1)
        self.assertTrue(text.startswith('Shader converter use: REFUSED'))

    def test_another_image_loading_the_runtime_is_refused(self) -> None:
        self.engine()
        self.write('PlugIns/Other.appex/Other', image(tool.DEPENDENCY))
        self.assertEqual(tool.check(self.app), ['PlugIns/Other.appex/Other loads the shader converter'])

    def test_no_script_or_workflow_rewrites_the_runtime(self) -> None:
        rewriting = re.compile(r'(install_name_tool|\bstrip\b|\blipo\b|vtool|bitcode_strip)[^\n]*libmetalirconverter'
                               r'|libmetalirconverter[^\n]*(install_name_tool|\bstrip\b|\blipo\b|vtool|bitcode_strip)')
        offenders = []
        for folder in ('build-utils', '.github', 'packages', 'tools'):
            for path in (ROOT / folder).rglob('*'):
                if path.suffix in ('.py', '.sh', '.yml', '.yaml', '.rb', '.cmake', '.podspec') and path.is_file():
                    if rewriting.search(path.read_text(encoding='utf-8', errors='replace')):
                        offenders.append(str(path.relative_to(ROOT)))
        self.assertEqual(offenders, [])


if __name__ == '__main__':
    unittest.main()
