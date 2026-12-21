#!/usr/bin/env python3
"""Authenticate the completed RPCS3 iOS static dependencies bundle without rebuilding it.

Authenticates the 90-day protected GitHub Actions artifact produced by
.github/workflows/rpcs3-static-deps.yml (prebuilt static iOS arm64 LLVM 22 and
pinned FFmpeg 8.1.1). Deliberately independent of host bridge and canonical
RPCS3 Core delta changes so the bundle stays reusable across Core builds for
its full 90-day retention window.
"""
from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path, PurePosixPath
import re
import stat
import subprocess
import zipfile

ROOT = Path(__file__).resolve().parents[2]
REPOSITORY = "TarbleFR/RewindBox"
WORKFLOW = ".github/workflows/rpcs3-static-deps.yml"
PRODUCER = "build-utils/rpcs3/build_rpcs3_static_deps.py"
LLVM_PATCH = "build-utils/rpcs3/llvm-aarch64-ghc-emergency-spill.patch"
LLVM_APPLY = "build-utils/apply_rpcs3_llvm_patch.py"
CANONICAL = "build-utils/rpcs3/canonical-source.json"
JOB_NAME = "Build pinned iOS arm64 LLVM 22 and FFmpeg 8.1.1"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest()


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def api_to_file(endpoint: str, target: Path) -> None:
    with target.open("wb") as stream:
        subprocess.run(
            ["gh", "api", f"repos/{REPOSITORY}/{endpoint}"],
            cwd=ROOT,
            stdout=stream,
            check=True,
            timeout=600,
        )


def safe_name(name: str) -> PurePosixPath:
    path = PurePosixPath(name)
    require(
        isinstance(name, str)
        and bool(name)
        and bool(path.parts)
        and not path.is_absolute()
        and "\\" not in name
        and ".." not in path.parts
        and path.as_posix() == (name[:-1] if name.endswith("/") else name),
        "Unsafe/noncanonical artifact path: " + repr(name),
    )
    return path


def validate_run(run: dict, jobs: dict, run_id: int, source: str) -> dict:
    require(re.fullmatch(r"[0-9a-f]{40}", source) is not None, "Expected exact static-deps source SHA")
    require(
        run["id"] == run_id and run["head_sha"] == source and run["path"] == WORKFLOW,
        "Static-deps workflow/source binding differs",
    )
    require(
        run["status"] == "completed" and run["conclusion"] == "success",
        "Static-deps producer run did not succeed",
    )
    require(jobs["total_count"] == len(jobs["jobs"]), "Incomplete static-deps job metadata")
    matched = [j for j in jobs["jobs"] if j["name"] == JOB_NAME]
    require(len(matched) == 1, "Missing or ambiguous static-deps job")
    job = matched[0]
    require(
        job["run_id"] == run_id
        and job["head_sha"] == source
        and job["status"] == "completed"
        and job["conclusion"] == "success",
        "Static-deps job did not succeed on the expected source",
    )
    return job


def checked_zip(path: Path, metadata: dict, *, run_id: int, source: str) -> zipfile.ZipFile:
    require(metadata["name"] == f"RPCS3-static-deps-{source}", "Wrong static-deps artifact name")
    require(metadata["expired"] is False, "Static-deps artifact expired; rerun rpcs3-static-deps.yml")
    origin = metadata["workflow_run"]
    require(origin["id"] == run_id and origin["head_sha"] == source, "Static-deps artifact run/source differs")
    require(
        path.stat().st_size == metadata["size_in_bytes"]
        and metadata["digest"] == "sha256:" + sha256_file(path),
        "Static-deps archive size or SHA-256 differs",
    )
    archive = zipfile.ZipFile(path)
    names = archive.namelist()
    require(len(names) == len(set(names)), "Duplicate ZIP member in static-deps artifact")
    for member in archive.infolist():
        safe_name(member.filename)
        mode = (member.external_attr >> 16) & 0xFFFF
        require(
            not stat.S_ISLNK(mode)
            and (not stat.S_IFMT(mode) or stat.S_ISREG(mode) or stat.S_ISDIR(mode)),
            "Nonregular ZIP member in static-deps artifact",
        )
    require(archive.testzip() is None, "Static-deps ZIP CRC failure")
    return archive


def verify_manifest(root: Path, expected: dict) -> None:
    require(isinstance(expected, dict) and bool(expected), "Empty static-deps manifest")
    require(root.is_dir() and not root.is_symlink(), f"Missing static-deps directory: {root}")
    actual = set()
    for p in root.rglob("*"):
        require(not p.is_symlink(), f"Static-deps prefix contains symlink: {p}")
        if p.is_file():
            actual.add(p.relative_to(root).as_posix())
    require(actual == set(expected), f"Static-deps file set differs under {root.name}")
    for rel, entry in expected.items():
        safe_name(rel)
        p = root / rel
        require(
            set(entry) == {"bytes", "sha256"}
            and type(entry["bytes"]) is int
            and p.stat().st_size == entry["bytes"]
            and sha256_file(p) == entry["sha256"],
            f"Static-deps file differs: {root.name}/{rel}",
        )


def verify_package(package: Path, source_commit: str, *, expected_compiler: str | None = None) -> dict:
    producer = load_module("rpcs3_static_deps_producer", ROOT / PRODUCER)
    manifest = json.loads((ROOT / CANONICAL).read_bytes())
    llvm_expected = manifest["llvm_aarch64_ghc_patch"]
    receipt_path = package / "receipt.json"
    receipt = json.loads(receipt_path.read_bytes())

    require(receipt.get("schema") == 1 and receipt.get("status") == "static_deps_built", "Bad static-deps receipt status")
    require(
        receipt["upstream_commit"] == producer.UPSTREAM_COMMIT == manifest["upstream_commit"]
        and receipt["ios_deployment_target"] == producer.IOS_DEPLOYMENT_TARGET,
        "Static-deps upstream commit or iOS target differs",
    )
    require(
        all(receipt[k] is False for k in ("core_built", "ipa_built", "device_tested")),
        "Static-deps receipt exceeds scope",
    )
    inputs = receipt["inputs"]
    require(
        inputs["producer_sha256"] == sha256_file(ROOT / PRODUCER)
        and inputs["llvm_patch_sha256"] == sha256_file(ROOT / LLVM_PATCH) == llvm_expected["patch_sha256"]
        and inputs["llvm_apply_script_sha256"] == sha256_file(ROOT / LLVM_APPLY)
        and inputs["ffmpeg_version"] == producer.FFMPEG_VERSION
        and inputs["ffmpeg_sha256"] == producer.FFMPEG_SHA256,
        "Static-deps inputs no longer match current repo pins; rebuild rpcs3-static-deps.yml",
    )
    if expected_compiler is not None:
        require(
            receipt["host"]["clang"] == expected_compiler,
            f"Static-deps compiler differs ({receipt['host']['clang']} != {expected_compiler}); rebuild rpcs3-static-deps.yml",
        )

    llvm_info = receipt["llvm"]
    require(
        llvm_info["commit"] == llvm_expected["llvm_commit"]
        and llvm_info["patch_sha256"] == llvm_expected["patch_sha256"]
        and llvm_info["postimage_sha256"] == llvm_expected["postimage_sha256"]
        and llvm_info["smoke_resolved_libs_count"] >= 60,
        "Static-deps LLVM pin/patch/smoke check differs",
    )
    llvm_root = package / llvm_info["directory"]
    verify_manifest(llvm_root, llvm_info["files"])
    require((llvm_root / "lib/cmake/llvm/LLVMConfig.cmake").is_file(), "Missing prebuilt LLVMConfig.cmake")
    require((llvm_root / "include/llvm/IR/IntrinsicsAArch64.h").is_file(), "Missing prebuilt IntrinsicsAArch64.h")

    ffmpeg_info = receipt["ffmpeg"]
    require(
        ffmpeg_info["version"] == producer.FFMPEG_VERSION and ffmpeg_info["source_sha256"] == producer.FFMPEG_SHA256,
        "Static-deps FFmpeg version/source differs",
    )
    ffmpeg_root = package / ffmpeg_info["directory"]
    verify_manifest(ffmpeg_root, ffmpeg_info["files"])

    return {
        "package_root": str(package.resolve()),
        "receipt_path": str(receipt_path.resolve()),
        "receipt_sha256": sha256_file(receipt_path),
        "source": source_commit,
        "llvm_root": str(llvm_root.resolve()),
        "llvm_archives_count": llvm_info["archives_count"],
        "llvm_total_objects": llvm_info["total_objects"],
        "llvm_patch_sha256": llvm_info["patch_sha256"],
        "ffmpeg_root": str(ffmpeg_root.resolve()),
        "ffmpeg_version": ffmpeg_info["version"],
        "compiler": receipt["host"]["clang"],
        "xcode": receipt["host"]["xcode"],
    }


def authenticate(
    run_id: int,
    source_commit: str,
    output: Path,
    *,
    download: bool = True,
    expected_compiler: str | None = None,
    expected_receipt_sha256: str | None = None,
    expected_artifact_sha256: str | None = None,
) -> dict:
    output = Path(output).resolve()
    if download:
        require(not output.exists(), "Static-deps output already exists; use a new dedicated directory")
        output.mkdir(parents=True)
        api_to_file(f"actions/runs/{run_id}", output / "run.json")
        api_to_file(f"actions/runs/{run_id}/jobs?filter=latest&per_page=100", output / "jobs.json")
        api_to_file(f"actions/runs/{run_id}/artifacts?per_page=100", output / "artifacts.json")

    run = json.loads((output / "run.json").read_bytes())
    jobs = json.loads((output / "jobs.json").read_bytes())
    job = validate_run(run, jobs, run_id, source_commit)
    artifacts = json.loads((output / "artifacts.json").read_bytes())
    require(artifacts["total_count"] == len(artifacts["artifacts"]), "Incomplete static-deps artifact list")
    matches = [a for a in artifacts["artifacts"] if a["name"] == f"RPCS3-static-deps-{source_commit}"]
    require(len(matches) == 1, "Missing/ambiguous RPCS3-static-deps artifact")
    listed = matches[0]
    meta_path = output / "static-deps-artifact.json"
    zip_path = output / "static-deps.zip"
    if download:
        api_to_file(f"actions/artifacts/{listed['id']}", meta_path)
        api_to_file(f"actions/artifacts/{listed['id']}/zip", zip_path)
    metadata = json.loads(meta_path.read_bytes())
    require(metadata == listed, "Static-deps artifact metadata changed between list/read")
    extracted = output / "extracted"
    with checked_zip(zip_path, metadata, run_id=run_id, source=source_commit) as archive:
        if not extracted.exists():
            extracted.mkdir()
            archive.extractall(extracted)
    if expected_artifact_sha256 is not None:
        require(sha256_file(zip_path) == expected_artifact_sha256, "Static-deps artifact ZIP SHA-256 differs from pin")
    result = verify_package(extracted, source_commit, expected_compiler=expected_compiler)
    if expected_receipt_sha256 is not None:
        require(result["receipt_sha256"] == expected_receipt_sha256, "Static-deps receipt SHA-256 differs from pin")
    result.update({
        "run": run_id,
        "run_attempt": run["run_attempt"],
        "job": job["id"],
        "artifact": {
            "id": metadata["id"],
            "name": metadata["name"],
            "bytes": zip_path.stat().st_size,
            "sha256": sha256_file(zip_path),
            "expires_at": metadata["expires_at"],
        },
        "metadata_paths": {
            name: str((output / name).resolve())
            for name in ("run.json", "jobs.json", "artifacts.json", "static-deps-artifact.json")
        },
        "metadata_sha256": {
            name: sha256_file(output / name)
            for name in ("run.json", "jobs.json", "artifacts.json", "static-deps-artifact.json")
        },
    })
    return result
