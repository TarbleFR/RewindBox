#!/usr/bin/env python3
"""Emit and run the exact reviewed Core 610 recipe without editing the frozen a4 recipe.

Identical to build_rpcs3_mvk_cache_core.py except for the recipe patch, whose only
difference is the gate it calls (.github/diagnostics/rpcs3_core610.py).
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
ORIGINAL = ROOT / "build-utils/build_rpcs3_embedded_core.sh"
PATCH = Path(__file__).with_name("patches") / "core610-recipe.patch"
BEFORE = "ec79fb073908151d8413a201ef61d242078d363eb317395b6c98f01421eb9a5d"
AFTER = "84c69a95a16e82a18e3e75ddcf9608bd87587f867c5ac86324a0d4328a962567"
PATCH_SHA = "7ad2bcf20680d948f22ac89e474b2a600f8bd4c910d82646a84bb5886019525a"


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def recipe_bytes():
    if digest(ORIGINAL) != BEFORE or digest(PATCH) != PATCH_SHA:
        raise ValueError("frozen Core recipe or reviewed candidate recipe patch changed")
    with tempfile.TemporaryDirectory(prefix="rpcs3-core610-recipe-") as temporary:
        work = Path(temporary).resolve()
        destination = work / "build-utils/build_rpcs3_embedded_core.sh"
        destination.parent.mkdir()
        destination.write_bytes(ORIGINAL.read_bytes())
        subprocess.run(["git", "apply", "--check", "--unsafe-paths", "--directory", str(work), str(PATCH)],
                       cwd=ROOT, check=True, capture_output=True)
        subprocess.run(["git", "apply", "--unsafe-paths", "--directory", str(work), str(PATCH)],
                       cwd=ROOT, check=True, capture_output=True)
        result = destination.read_bytes()
        if hashlib.sha256(result).hexdigest() != AFTER:
            raise ValueError("candidate Core recipe postimage changed")
        subprocess.run(["bash", "-n", str(destination)], check=True)
    return result


def emit(destination):
    data = recipe_bytes()
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists() and destination.read_bytes() != data:
        raise ValueError("refusing to overwrite an unrelated generated recipe")
    destination.write_bytes(data)
    return {"original_recipe_sha256": BEFORE, "recipe_patch_sha256": PATCH_SHA,
            "candidate_recipe_sha256": AFTER, "frozen_recipe_modified": False}


FFMPEG_VERSION = "8.1.1"
FFMPEG_SHA256 = "b6863adde98898f42602017462871b5f6333e65aec803fdd7a6308639c52edf3"
FFMPEG_REQUIRED_LIBS = ("avformat", "avcodec", "swscale", "swresample", "avutil")


def _ffmpeg_tree_ready(root: Path) -> bool:
    return (
        (root / "include/libavutil/ffversion.h").is_file()
        and all((root / "lib" / f"lib{lib}.a").is_file() and (root / "lib" / f"lib{lib}.a").stat().st_size > 0
                for lib in FFMPEG_REQUIRED_LIBS)
    )


def stage_ffmpeg_cache(cache_dir: Path, work: Path) -> bool:
    """Copy a previously built pinned FFmpeg iOS arm64 tree into WORK_ROOT/deps if complete."""
    if not _ffmpeg_tree_ready(cache_dir):
        return False
    target = work / "deps" / f"ffmpeg-{FFMPEG_VERSION}-ios-arm64"
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(cache_dir, target, symlinks=True)
    return True


def populate_ffmpeg_cache(work: Path, cache_dir: Path) -> bool:
    """Persist a freshly built pinned FFmpeg iOS arm64 tree for later CI runs."""
    built = work / "deps" / f"ffmpeg-{FFMPEG_VERSION}-ios-arm64"
    if not _ffmpeg_tree_ready(built) or _ffmpeg_tree_ready(cache_dir):
        return False
    cache_dir.parent.mkdir(parents=True, exist_ok=True)
    staging = cache_dir.parent / f".{cache_dir.name}.staging-{os.getpid()}"
    if staging.exists():
        shutil.rmtree(staging)
    shutil.copytree(built, staging, symlinks=True)
    if cache_dir.exists():
        shutil.rmtree(cache_dir)
    staging.replace(cache_dir)
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--proof", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--work-root", type=Path)
    parser.add_argument("--ffmpeg-cache", type=Path,
                        help="Optional external cache directory for the pinned FFmpeg iOS arm64 static prefix")
    parser.add_argument("--recipe-output", type=Path,
                        default=ROOT / "build/rpcs3-core-diagnostics/core610-recipe.sh")
    parser.add_argument("--materialize-only", action="store_true")
    args = parser.parse_args()
    receipt = emit(args.recipe_output.resolve())
    if args.materialize_only:
        print(json.dumps(receipt))
        return
    if not args.proof or not args.output or not args.work_root:
        parser.error("--proof, --output and --work-root are required for the actual build")
    proof, output, work = args.proof.resolve(), args.output.resolve(), args.work_root.resolve()
    if output.exists() or work.exists() or output == work or output in work.parents or work in output.parents:
        raise ValueError("Core output/work must be separate new dedicated directories")
    ffmpeg_cache = args.ffmpeg_cache.resolve() if args.ffmpeg_cache else None
    if ffmpeg_cache and (ffmpeg_cache in (work, output) or work in ffmpeg_cache.parents or output in ffmpeg_cache.parents):
        raise ValueError("FFmpeg cache directory must be outside Core work and output directories")
    gate = ROOT / ".github/diagnostics/rpcs3_core610.py"
    subprocess.run([sys.executable, str(gate), "--verify-package", str(proof)], cwd=ROOT, check=True)
    data = json.loads(proof.read_text())
    # Keep the historical include-root spelling for compiler cache relevance,
    # while copying the whole newly built and authenticated package. No object
    # or dependency from the displaced historical cache is consumed.
    work.mkdir(parents=True)
    staged = work / "moltenvk-1.4.2-compile-qos"
    shutil.copytree(data["dependency"]["package_root"], staged, symlinks=False)
    if ffmpeg_cache and stage_ffmpeg_cache(ffmpeg_cache, work):
        print(f"INFO: staged cached FFmpeg {FFMPEG_VERSION} iOS arm64 prefix from {ffmpeg_cache}")
    data["staged_package_root"] = str(staged)
    proof.write_text(json.dumps(data, indent=2) + "\n")
    subprocess.run([sys.executable, str(gate), "--verify-package", str(proof)], cwd=ROOT, check=True)
    env = dict(os.environ, WORK_ROOT=str(work), OUTPUT_DIR=str(output), BUILD_JOBS="3",
               RPCS3_REPOSITORY="https://github.com/XITRIX/rpcs3.git",
               RPCS3_COMMIT="22f1152783cef1f7e04af7b1c895173e28fd5b03", RPCS3_IOS_ABI="30",
               IOS_DEPLOYMENT_TARGET="16.3", MOLTENVK_VERSION="1.4.2",
               FFMPEG_VERSION=FFMPEG_VERSION,
               FFMPEG_SHA256=FFMPEG_SHA256,
               RPCS3_MVK_CANDIDATE_PROOF=str(proof),
               RPCS3_MVK_CANDIDATE_PACKAGE=str(staged))
    proof.parent.mkdir(parents=True, exist_ok=True)
    (proof.parent / "core610-recipe.json").write_text(json.dumps(receipt, indent=2) + "\n")
    with (proof.parent / "build.log").open("wb") as log:
        # Preserve live compiler/linker output and the exact diagnostic bytes.
        process = subprocess.Popen(["bash", str(args.recipe_output.resolve())], cwd=ROOT, env=env,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for block in iter(lambda: process.stdout.read1(65536), b""):
            log.write(block)
            log.flush()
            sys.stdout.buffer.write(block)
            sys.stdout.buffer.flush()
        code = process.wait()
    if code:
        raise RuntimeError(f"candidate Core build failed with exit code {code}; original recipe remains unchanged")
    if ffmpeg_cache and populate_ffmpeg_cache(work, ffmpeg_cache):
        print(f"INFO: saved built FFmpeg {FFMPEG_VERSION} iOS arm64 prefix into {ffmpeg_cache}")
    data["compiled_source_root"] = str(work / "rpcs3")
    data["build_root"] = str(work / "build")
    data["build_recipe"] = receipt
    proof.write_text(json.dumps(data, indent=2) + "\n")


if __name__ == "__main__":
    main()
