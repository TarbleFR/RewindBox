#!/usr/bin/env python3
"""Parallel runner for the frozen RPCS3 iOS startup syntax gate.

Imports UNITS, NATIVE_SIMD_UNITS and verify_native_simd_dependencies directly
from the untouched build-utils/rpcs3_core_syntax_gate.py (keeping CORE_INPUTS
byte-identical) and executes the exact same 47 clang++ -fsyntax-only checks in
parallel across BUILD_JOBS workers (heaviest translation units scheduled first).
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor, as_completed
import importlib.util
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
GATE_PATH = ROOT / "build-utils/rpcs3_core_syntax_gate.py"

# Measured heaviest units first (LPT scheduling avoids tail stragglers on 3-4 cores).
HEAVY_ORDER = {
    "SPULLVMRecompiler.cpp": 0,
    "RPCS3IOS.cpp": 1,
    "PPUThread.cpp": 2,
    "VKGSRender.cpp": 3,
    "BufferUtils.cpp": 4,
    "VKResourceManager.cpp": 5,
    "VKTextureCache.cpp": 6,
    "SPUThread.cpp": 7,
    "System.cpp": 8,
    "PPUTranslator.cpp": 9,
    "RSXThread.cpp": 10,
    "SPUCommonRecompiler.cpp": 11,
    "PPUModule.cpp": 12,
    "RPCS3IOSPerformance.cpp": 13,
    "RPCS3IOSSettings.cpp": 14,
}


def load_frozen_gate():
    spec = importlib.util.spec_from_file_location("rpcs3_core_syntax_gate_frozen", GATE_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main(database: Path) -> None:
    gate = load_frozen_gate()
    units = gate.UNITS
    native_simd_units = gate.NATIVE_SIMD_UNITS
    verify_native_simd = gate.verify_native_simd_dependencies

    build = database.resolve().parent
    entries = [
        entry for entry in json.loads(database.read_text())
        if Path(entry["file"]).name in units
        and (
            Path(entry["file"]).name != "memory.cpp"
            or entry["file"].replace("\\", "/").endswith("/Emu/RSX/VK/vkutils/memory.cpp")
        )
    ]
    found = {Path(entry["file"]).name for entry in entries}
    if found != units:
        raise RuntimeError("Missing startup units: " + str(units - found))

    commands = []
    generated_maps = set()
    for entry in entries:
        args = list(entry.get("arguments") or shlex.split(entry["command"]))
        # Strip leading ccache launcher for -fsyntax-only (ccache cannot cache syntax checks).
        if len(args) >= 2 and Path(args[0]).name == "ccache":
            args = args[1:]
        for arg in args:
            if arg.startswith("@"):
                response = (Path(entry["directory"]) / arg[1:]).resolve()
                if not response.exists():
                    if response.suffix != ".modmap":
                        raise RuntimeError(f"Missing compiler response file: {response}")
                    generated_maps.add(str(response.relative_to(build)))
        result = []
        skip = False
        for arg in args:
            if skip:
                skip = False
                continue
            if arg in ("-o", "-MF", "-MT", "-MQ"):
                skip = True
                continue
            if arg in ("-c", "-MD", "-MMD"):
                continue
            result.append(arg)
        result.append("-fsyntax-only")
        commands.append((entry, result))

    jobs = max(1, int(os.environ.get("BUILD_JOBS") or os.cpu_count() or 3))
    if generated_maps:
        print("Generate actual CMake module maps before syntax checking", flush=True)
        subprocess.run(
            ["cmake", "--build", str(build), "--parallel", str(jobs), "--target", *sorted(generated_maps)],
            check=True,
        )
        for relative in generated_maps:
            if not (build / relative).is_file():
                raise RuntimeError(f"CMake did not generate required module map: {relative}")

    commands.sort(key=lambda item: (HEAVY_ORDER.get(Path(item[0]["file"]).name, 100), Path(item[0]["file"]).name))
    dependencies = build / "rpcs3-native-simd-dependencies"
    dependencies.mkdir(parents=True, exist_ok=True)

    def run_unit(entry, command):
        name = Path(entry["file"]).name
        cmd = list(command)
        dependency = None
        if name in native_simd_units:
            dependency = dependencies / (name + ".d")
            dependency.unlink(missing_ok=True)
            cmd.extend(["-MD", "-MF", str(dependency), "-MT", name + ".o"])
        proc = subprocess.run(cmd, cwd=entry["directory"], capture_output=True, text=True, check=False)
        output = (proc.stdout or "") + (proc.stderr or "")
        if proc.returncode != 0:
            return name, False, output, None
        if dependency is not None:
            try:
                digest = verify_native_simd(dependency)
                return name, True, output, digest
            except RuntimeError as error:
                return name, False, output + "\n" + str(error), None
        return name, True, output, None

    t0 = time.monotonic()
    failed = []
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = [pool.submit(run_unit, entry, command) for entry, command in commands]
        for fut in as_completed(futures):
            name, ok, output, simd_digest = fut.result()
            print(f"iOS syntax gate: {name}", flush=True)
            if output.strip():
                print(output.rstrip(), flush=True)
            if not ok:
                failed.append(name)
            elif simd_digest is not None:
                print(f"PASS native SIMD dependency closure: {name} no sse2neon.h sha256={simd_digest}", flush=True)

    if failed:
        raise RuntimeError("iOS syntax errors in: " + ", ".join(sorted(failed)))
    elapsed = time.monotonic() - t0
    print(f"PASS: actual compiler, target, flags and module maps for all {len(units)} startup units ({elapsed:.1f}s, jobs={jobs})", flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: run_syntax_gate_parallel.py <compile_commands.json>")
    main(Path(sys.argv[1]))
