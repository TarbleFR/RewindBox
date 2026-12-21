#!/usr/bin/env python3
"""Fetch only the 20 pinned non-LLVM iOS submodules of XITRIX/rpcs3 in parallel.

Skips the 8 submodules that are prebuilt (LLVM 22, FFmpeg 8.1.1) or disabled/dummy
on RPCS3_FRONTEND=IOS (FAudio, SDL, miniupnp, opencv, discord-rpc, feralinteractive),
and fetches each required submodule directly by its pinned commit SHA from git ls-tree
without cloning default branches or unused nested submodules (e.g. cubeb/googletest).
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import configparser
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
from urllib.parse import urljoin

UPSTREAM_REPOSITORY = "https://github.com/XITRIX/rpcs3.git"

# Exact 20 non-LLVM submodules configured or header-included when RPCS3_FRONTEND=IOS.
REQUIRED_IOS_SUBMODULES = (
    "3rdparty/7zip/7zip",
    "3rdparty/GPUOpen/VulkanMemoryAllocator",
    "3rdparty/OpenAL/openal-soft",
    "3rdparty/SoundTouch/soundtouch",
    "3rdparty/asmjit/asmjit",
    "3rdparty/cubeb/cubeb",
    "3rdparty/curl/curl",
    "3rdparty/fusion/fusion",
    "3rdparty/glslang/glslang",
    "3rdparty/hidapi/hidapi",
    "3rdparty/libpng/libpng",
    "3rdparty/libusb/libusb",
    "3rdparty/protobuf/protobuf",
    "3rdparty/pugixml",
    "3rdparty/rtmidi/rtmidi",
    "3rdparty/stblib/stb",
    "3rdparty/wolfssl/wolfssl",
    "3rdparty/yaml-cpp/yaml-cpp",
    "3rdparty/zlib/zlib",
    "3rdparty/zstd/zstd",
)


def resolve_url(base_repo_url: str, raw_url: str) -> str:
    raw_url = raw_url.strip()
    if raw_url.startswith(("https://", "http://", "ssh://", "git://")):
        return raw_url
    base = base_repo_url.rstrip("/") + "/"
    resolved = urljoin(base, raw_url)
    if not resolved.startswith("https://"):
        raise ValueError(f"unexpected resolved submodule URL: {raw_url!r} -> {resolved!r}")
    return resolved


def parse_gitmodules(source: Path, base_repo_url: str) -> dict[str, str]:
    cp = configparser.ConfigParser()
    cp.read(source / ".gitmodules", encoding="utf-8")
    mapping = {}
    for section in cp.sections():
        if "path" in cp[section] and "url" in cp[section]:
            mapping[cp[section]["path"].strip()] = resolve_url(base_repo_url, cp[section]["url"])
    return mapping


def parse_gitlinks(source: Path) -> dict[str, str]:
    raw = subprocess.check_output(["git", "-C", str(source), "ls-tree", "-rz", "HEAD"])
    links = {}
    for entry in raw.split(b"\0"):
        if not entry:
            continue
        meta, name = entry.split(b"\t", 1)
        _mode, kind, blob = meta.decode().split()
        if kind == "commit":
            links[name.decode()] = blob
    return links


def fetch_one(source: Path, rel: str, url: str, commit: str, retries: int = 3) -> tuple[str, float]:
    t0 = time.monotonic()
    dest = source / rel
    last_err = None
    for attempt in range(1, retries + 1):
        try:
            if dest.exists():
                shutil.rmtree(dest)
            dest.mkdir(parents=True, exist_ok=True)
            subprocess.run(["git", "init", "-q", str(dest)], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(dest), "remote", "add", "origin", url], check=True, capture_output=True)
            subprocess.run(
                ["git", "-C", str(dest), "fetch", "--depth", "1", "--no-tags", "origin", commit],
                check=True,
                capture_output=True,
                timeout=180,
            )
            subprocess.run(["git", "-C", str(dest), "checkout", "-q", "--detach", "FETCH_HEAD"], check=True, capture_output=True)
            actual = subprocess.check_output(["git", "-C", str(dest), "rev-parse", "HEAD"], text=True).strip()
            if actual != commit:
                raise RuntimeError(f"commit mismatch for {rel}: {actual} != {commit}")
            return rel, time.monotonic() - t0
        except Exception as exc:
            last_err = exc
            if attempt < retries:
                time.sleep(attempt * 2)
    raise RuntimeError(f"failed to fetch submodule {rel} ({url} @ {commit}): {last_err}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="pinned XITRIX/rpcs3 checkout")
    parser.add_argument("--repository", default=os.environ.get("RPCS3_REPOSITORY", UPSTREAM_REPOSITORY))
    parser.add_argument("--jobs", type=int, default=8)
    args = parser.parse_args()

    source = args.source.resolve()
    urls = parse_gitmodules(source, args.repository)
    links = parse_gitlinks(source)
    missing_urls = [sm for sm in REQUIRED_IOS_SUBMODULES if sm not in urls]
    missing_links = [sm for sm in REQUIRED_IOS_SUBMODULES if sm not in links]
    if missing_urls or missing_links:
        raise SystemExit(f"Missing submodule metadata: urls={missing_urls}, gitlinks={missing_links}")

    t0 = time.monotonic()
    failures = []
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        futures = {
            pool.submit(fetch_one, source, sm, urls[sm], links[sm]): sm
            for sm in REQUIRED_IOS_SUBMODULES
        }
        for fut in as_completed(futures):
            sm = futures[fut]
            try:
                rel, dt = fut.result()
                print(f"  fetched {rel} ({links[rel][:10]}) in {dt:.1f}s", flush=True)
            except Exception as exc:
                failures.append(str(exc))

    if failures:
        raise SystemExit("Submodule fetch failures:\n" + "\n".join(failures))

    untracked = subprocess.check_output(["git", "-C", str(source), "ls-files", "--others", "-z"])
    if untracked:
        sample = [p.decode(errors="replace") for p in untracked.split(b"\0") if p][:10]
        raise SystemExit(f"Fetched submodules leaked untracked files into superproject: {sample}")

    elapsed = time.monotonic() - t0
    print(f"PASS: fetched {len(REQUIRED_IOS_SUBMODULES)} pinned iOS submodules in {elapsed:.1f}s", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
