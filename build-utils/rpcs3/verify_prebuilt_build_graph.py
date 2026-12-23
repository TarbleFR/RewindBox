#!/usr/bin/env python3
"""Verify selective ThinLTO and prebuilt LLVM linkage on the generated RPCS3 CMake build graph.

Runs alongside the frozen test/rpcs3_build264_gow3_core_test.py source contract
when RPCS3 links the authenticated prebuilt static iOS arm64 LLVM 22 SDK
(-DBUILD_LLVM=OFF -DLLVM_DIR=<prebuilt>/lib/cmake/llvm):
  1. Verifies selective -flto=thin on SPULLVMRecompiler.cpp, nv406e.cpp, RPCS3IOS.cpp.
  2. Verifies build.ninja enables -flto=thin on RPCS3Core link.
  3. Verifies CMakeCache.txt resolved LLVM_DIR inside the authenticated prebuilt root
     (never Homebrew /opt/homebrew) and linked prebuilt libLLVM*.a archives.
  4. Verifies zero third-party compile commands in compile_commands.json carry -flto=thin.
"""
from __future__ import annotations

import json
from pathlib import Path
import re
import sys


def require(cond: bool, msg: str) -> None:
    if not cond:
        raise SystemExit(msg)


def main() -> int:
    if len(sys.argv) != 3:
        raise SystemExit("usage: verify_prebuilt_build_graph.py <build-dir> <prebuilt-llvm-root>")

    build = Path(sys.argv[1]).resolve()
    llvm_root = Path(sys.argv[2]).resolve()
    database = build / "compile_commands.json"
    ninja_path = build / "build.ninja"
    cache_path = build / "CMakeCache.txt"

    require(database.is_file(), "CMake did not emit compile_commands.json")
    require(ninja_path.is_file(), "CMake did not emit build.ninja")
    require(cache_path.is_file(), "CMake did not emit CMakeCache.txt")

    commands = json.loads(database.read_text(encoding="utf-8"))
    for filename in ("SPULLVMRecompiler.cpp", "nv406e.cpp", "RPCS3IOS.cpp"):
        matches = [entry for entry in commands if entry["file"].endswith(filename)]
        require(len(matches) == 1, f"missing unique compile command for {filename}")
        cmd_str = matches[0].get("command") or " ".join(matches[0].get("arguments", []))
        require("-flto=thin" in cmd_str, f"selective ThinLTO is missing from {filename}")

    thirdparty_lto = [
        entry["file"] for entry in commands
        if "/3rdparty/" in entry["file"].replace("\\", "/")
        and "RPCS3Core.dir/" not in (entry.get("output") or (entry.get("command") or ""))
        and "-flto=thin" in (entry.get("command") or " ".join(entry.get("arguments", [])))
    ]
    require(not thirdparty_lto, f"ThinLTO leaked into 3rdparty compile commands: {thirdparty_lto[:5]}")

    cache_text = cache_path.read_text(encoding="utf-8", errors="replace")
    m = re.search(r"^LLVM_DIR:[A-Za-z_]+=(.+)$", cache_text, re.M)
    require(m is not None, "LLVM_DIR missing from CMakeCache.txt")
    resolved_llvm_dir = Path(m.group(1).strip()).resolve()
    require(
        resolved_llvm_dir.is_relative_to(llvm_root),
        f"LLVM_DIR escaped authenticated prebuilt SDK: {resolved_llvm_dir} not under {llvm_root}",
    )

    ninja_text = ninja_path.read_text(encoding="utf-8", errors="replace")
    require("-flto=thin" in ninja_text, "RPCS3Core final link does not enable ThinLTO")
    raw_llvm_archives = set(re.findall(r"[^\s\"'=;,:|]+/libLLVM[A-Za-z0-9_]+\.a", ninja_text))
    escaped = [
        raw for raw in sorted(raw_llvm_archives)
        if not (build / raw).resolve().is_relative_to(llvm_root)
    ]
    require(not escaped, f"build.ninja links libLLVM archives outside prebuilt SDK: {escaped[:5]}")
    require(
        len(raw_llvm_archives) >= 60,
        f"expected >=60 prebuilt libLLVM*.a in build.ninja under {llvm_root}, found {len(raw_llvm_archives)}",
    )
    require(
        "/opt/homebrew/opt/llvm@22/lib/libLLVM" not in ninja_text,
        "build.ninja unexpectedly links macOS Homebrew libLLVM instead of iOS prebuilt SDK",
    )

    print(
        f"PASS: prebuilt LLVM build graph verified ({len(raw_llvm_archives)} iOS static libLLVM archives under "
        f"{llvm_root.name}, selective ThinLTO intact, 0 third-party LTO leaks)",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
