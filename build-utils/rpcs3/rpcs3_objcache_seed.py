#!/usr/bin/env python3
"""Eviction-proof compiler (ccache) and Apple ld64 ThinLTO cache seed helper.

GitHub Actions shares a 10 GiB repository-wide cache quota across all workflows;
heavy Flutter/benchmark/other-engine caches regularly evict RPCS3's ccache.
This helper adds an automatic Tier-2 fallback backed by 30-day GitHub Actions
artifacts from the latest successful rpcs3-core610.yml run on Claude matching
the exact toolchain compatibility key (Xcode, iOS SDK, clang++, ccache, recipe).

Safety properties:
  - ccache runs with CCACHE_COMPILERCHECK=content and CCACHE_SLOPPINESS=none:
    every source, header, flag and compiler byte is hashed by ccache itself.
  - Apple ld64 -cache_path_lto hashes exact LLVM bitcode, summary graph and
    linker options for each cached ThinLTO module.
  - Restore is strictly fail-open: missing or mismatched seed falls back to a
    clean compile without ever blocking the Core build.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import platform
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
REPOSITORY = "TarbleFR/RewindBox"
WORKFLOW_FILE = "rpcs3-core610.yml"
SEED_PREFIX = "RPCS3-objcache-seed-"
MAX_LTO_CACHE_BYTES = 220 * 1024 * 1024  # 220 MiB uncompressed cap


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while chunk := fh.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest()


def cmd_out(*argv: str) -> str:
    return subprocess.check_output(list(argv), text=True, stderr=subprocess.DEVNULL).strip()


def compute_compat_key(recipe_sha: str, static_deps_sha: str) -> str:
    parts = [
        "v2",
        platform.system(),
        platform.machine(),
        recipe_sha,
        static_deps_sha,
    ]
    if platform.system() == "Darwin":
        try:
            parts.append(cmd_out("xcodebuild", "-version"))
            parts.append(cmd_out("xcrun", "--sdk", "iphoneos", "--show-sdk-version"))
            parts.append(cmd_out("xcrun", "--sdk", "iphoneos", "--show-sdk-build-version"))
            llvm = os.environ.get("HOST_LLVM_ROOT") or cmd_out("brew", "--prefix", "llvm@22")
            parts.append(cmd_out(str(Path(llvm) / "bin/clang++"), "--version").splitlines()[0])
            parts.append(cmd_out("ccache", "--version").splitlines()[0])
        except Exception:
            pass
    return hashlib.sha256("\n".join(parts).encode("utf-8")).hexdigest()[:16]


def safe_extract_zip(zip_path: Path, destination: Path) -> None:
    resolved_dest = destination.resolve()
    with zipfile.ZipFile(zip_path) as archive:
        if archive.testzip() is not None:
            raise ValueError("seed zip CRC failure")
        names = archive.namelist()
        if len(names) != len(set(names)):
            raise ValueError("duplicate member in seed zip")
        for member in archive.infolist():
            name = member.filename
            p = PurePosixPath(name)
            if not name or p.is_absolute() or ".." in p.parts or "\\" in name:
                raise ValueError(f"unsafe seed zip member: {name!r}")
            mode = (member.external_attr >> 16) & 0xFFFF
            if stat.S_ISLNK(mode):
                raise ValueError(f"symlink member in seed zip: {name!r}")
            target = (resolved_dest / name).resolve()
            if not target.is_relative_to(resolved_dest):
                raise ValueError(f"seed zip member escapes destination: {name!r}")
        archive.extractall(resolved_dest)


def ccache_file_count(ccache_dir: Path) -> int:
    if not ccache_dir.is_dir():
        return 0
    return sum(1 for p in ccache_dir.rglob("*") if p.is_file())


def prune_dir_by_mtime(directory: Path, max_bytes: int) -> tuple[int, int]:
    if not directory.is_dir():
        return 0, 0
    files = []
    for p in directory.rglob("*"):
        if p.is_symlink():
            p.unlink(missing_ok=True)
            continue
        if p.is_file():
            st = p.stat()
            files.append((st.st_mtime, st.st_size, p))
    files.sort(key=lambda item: item[0], reverse=True)
    kept_files = 0
    kept_bytes = 0
    for _mtime, size, path in files:
        if kept_bytes + size <= max_bytes or path.name == "llvmcache.timestamp":
            kept_bytes += size
            kept_files += 1
        else:
            path.unlink(missing_ok=True)
    return kept_files, kept_bytes


def restore_from_artifact(compat_key: str, ccache_dir: Path, lto_dir: Path) -> dict[str, object]:
    artifact_name = SEED_PREFIX + compat_key
    result: dict[str, object] = {
        "compat_key": compat_key,
        "artifact_name": artifact_name,
        "restored": False,
        "source_run": None,
        "source_artifact": None,
        "reason": "",
    }
    try:
        runs_raw = subprocess.check_output(
            ["gh", "api", f"repos/{REPOSITORY}/actions/workflows/{WORKFLOW_FILE}/runs?branch=Claude&status=success&per_page=15"],
            text=True,
            timeout=60,
        )
        runs = json.loads(runs_raw).get("workflow_runs", [])
    except Exception as exc:
        result["reason"] = f"unable to query workflow runs: {exc}"
        return result

    chosen = None
    for run in runs:
        run_id = run["id"]
        try:
            arts_raw = subprocess.check_output(
                ["gh", "api", f"repos/{REPOSITORY}/actions/runs/{run_id}/artifacts?per_page=50"],
                text=True,
                timeout=60,
            )
            arts = json.loads(arts_raw).get("artifacts", [])
        except Exception:
            continue
        for art in arts:
            if art.get("name") == artifact_name and art.get("expired") is False:
                chosen = (run_id, art)
                break
        if chosen is not None:
            break

    if chosen is None:
        result["reason"] = "no matching unexpired seed artifact found (bootstrap build)"
        return result

    run_id, art = chosen
    with tempfile.TemporaryDirectory(prefix="rpcs3-objcache-restore-") as tmp:
        tmp_path = Path(tmp)
        zip_path = tmp_path / "seed.zip"
        extracted = tmp_path / "extracted"
        extracted.mkdir()
        try:
            with zip_path.open("wb") as fh:
                subprocess.run(
                    ["gh", "api", f"repos/{REPOSITORY}/actions/artifacts/{art['id']}/zip"],
                    stdout=fh,
                    check=True,
                    timeout=300,
                )
            expected_digest = art.get("digest", "")
            if expected_digest.startswith("sha256:"):
                if "sha256:" + sha256_file(zip_path) != expected_digest:
                    raise ValueError("downloaded seed artifact digest mismatch")
            safe_extract_zip(zip_path, extracted)
            meta = json.loads((extracted / "seed-meta.json").read_bytes())
            if meta.get("schema") != 1 or meta.get("compat_key") != compat_key:
                raise ValueError("seed-meta.json compat_key mismatch")

            seed_ccache = extracted / "ccache"
            if seed_ccache.is_dir():
                if ccache_dir.exists():
                    shutil.rmtree(ccache_dir)
                ccache_dir.parent.mkdir(parents=True, exist_ok=True)
                shutil.copytree(seed_ccache, ccache_dir, symlinks=False)

            seed_lto = extracted / "lto-cache"
            if seed_lto.is_dir():
                if lto_dir.exists():
                    shutil.rmtree(lto_dir)
                lto_dir.parent.mkdir(parents=True, exist_ok=True)
                shutil.copytree(seed_lto, lto_dir, symlinks=False)

            result.update({
                "restored": True,
                "source_run": run_id,
                "source_artifact": art["id"],
                "source_bytes": zip_path.stat().st_size,
                "ccache_files": ccache_file_count(ccache_dir),
                "lto_files": ccache_file_count(lto_dir),
                "reason": f"restored from artifact {art['id']} (run {run_id})",
            })
        except Exception as exc:
            result["reason"] = f"seed restore skipped: {exc}"
    return result


def pack_seed(compat_key: str, ccache_dir: Path, lto_dir: Path, staging_dir: Path, source_sha: str, run_id: str) -> dict[str, object]:
    if staging_dir.exists():
        shutil.rmtree(staging_dir)
    staging_dir.mkdir(parents=True)

    # Compact/prune ccache and LTO cache before packaging so the artifact stays small (~80-150 MiB).
    if shutil.which("ccache") and ccache_dir.is_dir():
        subprocess.run(["ccache", "--cleanup"], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    cc_files = 0
    if ccache_dir.is_dir():
        dst_cc = staging_dir / "ccache"
        shutil.copytree(ccache_dir, dst_cc, symlinks=False)
        cc_files = ccache_file_count(dst_cc)

    lto_files, lto_bytes = prune_dir_by_mtime(lto_dir, MAX_LTO_CACHE_BYTES)
    if lto_dir.is_dir() and lto_files > 0:
        shutil.copytree(lto_dir, staging_dir / "lto-cache", symlinks=False)

    meta = {
        "schema": 1,
        "compat_key": compat_key,
        "source_sha": source_sha,
        "run_id": run_id,
        "ccache_files": cc_files,
        "lto_files": lto_files,
        "lto_bytes": lto_bytes,
    }
    (staging_dir / "seed-meta.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    return meta


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_key = sub.add_parser("compat-key")
    p_key.add_argument("--recipe-sha", required=True)
    p_key.add_argument("--static-deps-sha", default="none")

    p_res = sub.add_parser("restore")
    p_res.add_argument("--compat-key", required=True)
    p_res.add_argument("--ccache-dir", type=Path, required=True)
    p_res.add_argument("--lto-dir", type=Path, required=True)
    p_res.add_argument("--actions-cache-hit", default="")

    p_pack = sub.add_parser("pack")
    p_pack.add_argument("--compat-key", required=True)
    p_pack.add_argument("--ccache-dir", type=Path, required=True)
    p_pack.add_argument("--lto-dir", type=Path, required=True)
    p_pack.add_argument("--output", type=Path, required=True)
    p_pack.add_argument("--source-sha", default=os.environ.get("GITHUB_SHA", ""))
    p_pack.add_argument("--run-id", default=os.environ.get("GITHUB_RUN_ID", ""))

    args = parser.parse_args()
    if args.cmd == "compat-key":
        key = compute_compat_key(args.recipe_sha, args.static_deps_sha)
        print(key)
        return 0

    if args.cmd == "restore":
        existing = ccache_file_count(args.ccache_dir)
        if args.actions_cache_hit and existing >= 100:
            print(json.dumps({
                "compat_key": args.compat_key,
                "restored": False,
                "reason": f"Tier-1 actions/cache already populated ({existing} files)",
                "ccache_files": existing,
            }))
            return 0
        report = restore_from_artifact(args.compat_key, args.ccache_dir, args.lto_dir)
        print(json.dumps(report, indent=2))
        return 0

    if args.cmd == "pack":
        meta = pack_seed(args.compat_key, args.ccache_dir, args.lto_dir, args.output, args.source_sha, args.run_id)
        print(json.dumps(meta, indent=2))
        return 0

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
