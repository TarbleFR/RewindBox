#!/usr/bin/env python3
"""Embed NeoStation and third-party legal notices into a built iOS app.

This affects future builds only. It never rewrites an existing IPA asset.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import sys
from pathlib import Path

sys.dont_write_bytecode = True
from collect_build_source_evidence import collect as collect_source_evidence

ROOT = Path(__file__).resolve().parents[1]
LEGAL_ASSETS = ROOT / "assets" / "legal"

REQUIRED_LEGAL_FILES = (
    "THIRD_PARTY_NOTICES.md",
    "Lottie-Simple-License.txt",
    "Mau-Ali-Tab-Motion.txt",
    "Dolphin-COPYING.txt",
    "RPCS3-GPL-2.0.txt",
    "ARMSX2-GPL-3.0.txt",
    "StikJIT-MPL-2.0.txt",
    "NeoStation-Assets-CC-BY-NC-SA-4.0.txt",
    "RiiSU-ATTRIBUTION.md",
    "Canvas-ES-DE-ATTRIBUTION.md",
    # RewindBox Glacier: bundled menu presentation and System Art pack.
    "RewindBox-Glacier-ATTRIBUTION.md",
    "NeoStation-GPL-3.0.txt",
    "GameDB-PS3-GPL-3.0.txt",
    "Guest-Page-Relay-MIT.txt",
    "OnceUponATime-CC0-1.0.txt",
    # Build 450: the shader compilers vendored by neo_shader_kit.
    "glslang-LICENSE.txt",
    "SPIRV-Cross-Apache-2.0.txt",
    # Xbox 360: XeniOS, and Apple's Metal Shader Converter notices (the
    # maintainer's dossier text), shown in Settings > Legal and credits.
    "XeniOS-BSD-3-Clause.txt",
    "XeniOS-DXBC-notices.txt",
    "Apple-Metal-Shader-Converter-NOTICES.txt",
    # On-device Remote Pairing FFI (iOS 27+): jkcoxson/idevice (MIT).
    "idevice-MIT.txt",
    # GPL-2.0 2(a), GPL-3.0 5(a), Apache-2.0 4(b), MPL-2.0 3: which engines RewindBox modified, from which
    # upstream revision, and where the changes are (test/legal_modifications_notice_test.py keeps it current).
    "RewindBox-MODIFICATIONS.md",
)
# The Khronos SDK tag both shader compilers are vendored at
# (packages/neo_shader_kit/ios/ThirdParty/*/SOURCE.txt).
SHADER_COMPILERS_TAG = "vulkan-sdk-1.4.350.1"

# Notices for components actually used by the delivered integration.
# MeloNX now ships with its source-built native dependencies.
ADDITIONAL_NOTICE_COLLECTIONS = (
    ("melonx", "MeloNX"),
    ("textures", "Textures"),
    ("ppsspp", "PPSSPP"),
    ("packages", "Packages"),
    ("engines", "Engines"),
    # Xbox 360 (docs/xenios-playlist.md): XeniOS for XeniaCore, Apple's agreement
    # and acknowledgements for the Metal Shader Converter runtime it uses.
    ("xenios", "XeniOS"),
    ("hinoki", "Hinoki"),
    ("metal-shader-converter", "MetalShaderConverter"),
)
CATALOG_CREDIT_DOCUMENTS = (
    "CHEAT_CATALOG_SOURCES.md",
    "OVERLAY_SOURCES_AND_CREDITS.md",
    "HD_TEXTURE_CATALOG_SOURCES.md",
    "HD_TEXTURE_SOURCES_AND_CREDITS.md",
)
# Switch 2 (S2Arm): an application that carries S2Arm-native-identity.json (written by the pinned-engine embed step,
# components.s2arm) ships the S2Arm engine. Its licence and notice texts are collected by the engine producer
# (s2arm-engine.yml, build-utils/s2arm/engine/collect_licenses.py) from the engine's pinned sources and placed by that
# embed step in Legal/S2Arm with their manifest; --validate-only --app requires them for such an application.
S2ARM_IDENTITY = "S2Arm-native-identity.json"
S2ARM_LEGAL = "S2Arm"
S2ARM_NOTICE_MANIFEST = "license-sources.json"
S2ARM_REWINDBOX_NOTICE = "RewindBox-S2Arm-NOTICE.txt"
S2ARM_REQUIRED_NOTICES = (
    S2ARM_REWINDBOX_NOTICE,
    # Apache-2.0 section 4: the licence and the NOTICE; S2Arm's own table of the third parties it carries.
    "S2Arm/LICENSE", "S2Arm/NOTICE", "S2Arm/THIRD_PARTY_LICENSES.md",
    # The .NET runtime compiled ahead of time into the engine, and the compiler that did it.
    "dotnet/Microsoft.NETCore.App.Runtime.NativeAOT.ios-arm64/LICENSE.TXT",
    "dotnet/Microsoft.NETCore.App.Runtime.NativeAOT.ios-arm64/THIRD-PARTY-NOTICES.TXT",
    "dotnet/Microsoft.DotNet.ILCompiler/THIRD-PARTY-NOTICES.TXT",
    # Codecs and the GLSL compiler, from the source archives the engine build fetches.
    "libvpx/LICENSE", "libvpx/PATENTS", "opus/COPYING", "dav1d/COPYING", "glslang/LICENSE.txt",
    # Third parties in S2Arm's tree.
    "bcdec/LICENSE", "ns2pro-bridge/LICENSE", "Ryujinx/LICENSE.txt", "SPIRV-Cross/LICENSE",
    # NuGet packages with NativeAOT code kept in the engine (kept-code inventory of the engine build): from their
    # package archive, or from the pinned source commit of their nuspec (kind pinned-url, SHA-256 fixed by the collector).
    "dotnet/Gommon/content/LICENSE", "dotnet/Open.Nat.V2/LICENSE", "dotnet/Ryujinx.LibHac/LICENSE",
    "dotnet/System.IO.Hashing/THIRD-PARTY-NOTICES.TXT", "System.IO.Hashing/LICENSE.TXT",
    "Humanizer/license.txt", "RecyclableMemoryStream/LICENSE", "NetCoreServer/LICENSE", "MsgPack.Cli/LICENSE.txt",
    # The deko3d texture layout ported into nvn_tex.c (libnvn.a).
    "deko3d/LICENSE",
)
S2ARM_NO_NINTENDO_DATA = (
    "No Nintendo data ships with the S2Arm engine in this application: no system file, firmware, key, font or game "
    "content of a console. Its system data (S2ArmSystemData) is only fonts under the SIL Open Font License, the IANA "
    "time zone database and empty system data synthesised by S2Arm's generator."
)
S2ARM_SOURCE_KINDS = ("s2arm", "archive", "nuget", "pinned-url", "rewindbox")


def load_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def require_pinned_header(path: Path, expected: str) -> None:
    text = path.read_text(encoding="utf-8")
    marker = f"Pinned revision/tag: {expected}"
    if marker not in text:
        raise SystemExit(
            f"Legal notice {path.relative_to(ROOT)} is stale: expected {marker!r}"
        )


def copy_file(source: Path, destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, destination)


def validate_libretro_notices() -> dict[str, str]:
    """Return verified notice hashes, without claiming binary-source equivalence."""
    directory = LEGAL_ASSETS / "libretro"
    manifest = load_json(directory / "license-sources.json")
    cores = load_json(ROOT / "build-utils/libretro/cores.json")["cores"]
    expected = {core["id"] for core in cores}
    covered = [core for component in manifest["components"]
               for core in component["cores"]]
    if set(covered) != expected or len(covered) != len(set(covered)):
        raise SystemExit("Libretro notice coverage differs from the core catalog")
    entries = list(manifest["support_files"])
    for component in manifest["components"]:
        if not component["files"]:
            raise SystemExit(f"Missing license text: {component['component']}")
        entries.extend(component["files"])
        for core in cores:
            if core["id"] in component["cores"] and "release" in core:
                if component["license_reference_revision"] != core["release"]["commit"]:
                    raise SystemExit(f"Stale release license reference: {core['id']}")
    hashes = {}
    for entry in entries:
        name = entry["path"]
        if not name or Path(name).name != name or "\\" in name or name in hashes:
            raise SystemExit(f"Invalid or duplicate Libretro notice path: {name}")
        path = directory / name
        if not path.is_file() or not path.stat().st_size:
            raise SystemExit(f"Missing or empty Libretro notice: {name}")
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        if digest != entry["sha256"]:
            raise SystemExit(f"Changed Libretro notice: {name}")
        hashes[name] = digest
    for name in ("license-sources.json", "LIBRETRO_CORES.md"):
        path = directory / name
        if not path.is_file() or not path.stat().st_size:
            raise SystemExit(f"Missing or empty Libretro attribution record: {name}")
        hashes[name] = hashlib.sha256(path.read_bytes()).hexdigest()
    return hashes


def validate_additional_notices() -> dict[str, tuple[Path, str]]:
    """Collect exact notice bytes, not an assertion of binary/source identity."""
    result: dict[str, tuple[Path, str]] = {}

    def add(source: Path, target: str, expected: str | None = None) -> None:
        if target in result:
            raise SystemExit(f"Duplicate additional notice: {target}")
        if not source.is_file() or not source.stat().st_size:
            raise SystemExit(f"Missing or empty additional notice: {target}")
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        if expected is not None and digest != expected:
            raise SystemExit(f"Changed additional notice: {target}")
        result[target] = (source, digest)

    def filename(name: str) -> str:
        if not name or Path(name).name != name or "\\" in name or name in (".", ".."):
            raise SystemExit(f"Invalid additional notice path: {name}")
        return name

    for folder, target in ADDITIONAL_NOTICE_COLLECTIONS:
        directory = LEGAL_ASSETS / folder
        manifest_path = directory / "license-sources.json"
        if not manifest_path.is_file():
            raise SystemExit(f"Missing additional notice manifest: {folder}")
        manifest = load_json(manifest_path)
        if manifest.get("schema") != 1 or not manifest.get("components"):
            raise SystemExit(f"Invalid additional notice manifest: {folder}")
        for component in manifest["components"]:
            if not component.get("files"):
                raise SystemExit(f"Missing additional notice entries: {folder}")
            for entry in component["files"]:
                name = filename(entry["path"])
                digest = entry.get("sha256")
                if (not isinstance(digest, str) or len(digest) != 64
                        or any(c not in "0123456789abcdef" for c in digest)):
                    raise SystemExit(f"Invalid additional notice digest: {folder}/{name}")
                add(directory / name, f"{target}/{name}", digest)
                # Check duplicate notices against the existing native bundle
                # when the manifest explicitly identifies that local original.
                if entry.get("copied_from"):
                    original = (ROOT / entry["copied_from"]).resolve()
                    if not original.is_relative_to(ROOT) or not original.is_file():
                        raise SystemExit(f"Missing original notice: {folder}/{name}")
                    if hashlib.sha256(original.read_bytes()).hexdigest() != digest:
                        raise SystemExit(f"Stale copied notice: {folder}/{name}")
        add(manifest_path, f"{target}/license-sources.json")

    cheat_directory = ROOT / "docs/licenses/cheats"
    cheat_manifest = cheat_directory / "provenance.json"
    if not cheat_manifest.is_file():
        raise SystemExit("Missing additional notice manifest: cheats")
    cheat_entries = load_json(cheat_manifest).get("files", [])
    if not cheat_entries:
        raise SystemExit("Missing additional notice entries: cheats")
    for entry in cheat_entries:
        name = filename(entry["local_file"])
        add(cheat_directory / name, f"Cheats/{name}", entry["preserved_sha256"])
    add(cheat_manifest, "Cheats/provenance.json")
    add(cheat_directory / "README.md", "Cheats/README.md")

    for name in CATALOG_CREDIT_DOCUMENTS:
        add(ROOT / "docs" / name, f"Catalogs/{name}")
    return result


def s2arm_notice_errors(files: dict[str, bytes]) -> list[str]:
    """Problems of the S2Arm engine notices {path under Legal/S2Arm: bytes}; an empty list when complete: the manifest,
    every text it lists with its SHA-256 and size and nothing else, the required texts, the no-Nintendo-data statement."""
    def hexadecimal(value, length):
        return isinstance(value, str) and len(value) == length and all(c in "0123456789abcdef" for c in value)

    try:
        manifest = json.loads(files[S2ARM_NOTICE_MANIFEST])
    except (KeyError, ValueError):
        return [f"no readable {S2ARM_NOTICE_MANIFEST}"]
    s2arm = manifest.get("s2arm") if isinstance(manifest, dict) else None
    components = manifest.get("components") if isinstance(manifest, dict) else None
    if (not isinstance(s2arm, dict) or manifest.get("schema") != 1 or manifest.get("engine") != "S2Arm"
            or not hexadecimal(s2arm.get("commit"), 40) or not isinstance(components, list) or not components):
        return [f"{S2ARM_NOTICE_MANIFEST} is not an S2Arm notice manifest (schema, engine, S2Arm commit, components)"]
    errors: list[str] = []
    listed: set[str] = set()
    for component in components:
        entries = component.get("files") if isinstance(component, dict) else None
        if not isinstance(entries, list) or not entries or not isinstance(component.get("component"), str):
            errors.append(f"a component without its name or texts: {str(component)[:80]}")
            continue
        for entry in entries:
            path = entry.get("path") if isinstance(entry, dict) else None
            if (not isinstance(path, str) or path in listed or path == S2ARM_NOTICE_MANIFEST or "\\" in path
                    or any(not part or part.startswith(".") for part in path.split("/"))):
                errors.append(f"unsafe or repeated path: {path!r}")
                continue
            listed.add(path)
            source = entry.get("source")
            if (not hexadecimal(entry.get("sha256"), 64) or type(entry.get("bytes")) is not int
                    or not isinstance(source, dict) or source.get("kind") not in S2ARM_SOURCE_KINDS):
                errors.append(f"{path}: no SHA-256, size or source")
            elif path not in files:
                errors.append(f"{path} is missing")
            elif (len(files[path]) != entry["bytes"] or not files[path]
                  or hashlib.sha256(files[path]).hexdigest() != entry["sha256"]):
                errors.append(f"{path} differs from {S2ARM_NOTICE_MANIFEST}")
    unlisted = sorted(set(files) - listed - {S2ARM_NOTICE_MANIFEST})
    if unlisted:
        errors.append(f"not in {S2ARM_NOTICE_MANIFEST}: {', '.join(unlisted[:5])}")
    missing = [path for path in S2ARM_REQUIRED_NOTICES if path not in listed]
    if missing:
        errors.append("required texts missing: " + ", ".join(missing))
    if S2ARM_NO_NINTENDO_DATA not in files.get(S2ARM_REWINDBOX_NOTICE, b"").decode("utf-8", errors="replace"):
        errors.append(f"{S2ARM_REWINDBOX_NOTICE} does not state that no Nintendo data ships")
    return errors


def validate_s2arm_notices(app: Path) -> dict:
    """The S2Arm engine notices in Legal/S2Arm of an application that carries S2Arm-native-identity.json: complete
    (s2arm_notice_errors), the manifest the identity records, of the engine's S2Arm commit. Returns the manifest."""
    directory = app / "Legal" / S2ARM_LEGAL
    if not directory.is_dir():
        raise SystemExit(f"S2Arm identity requires the engine notices in Legal/{S2ARM_LEGAL}")
    files = {}
    for path in sorted(directory.rglob("*")):
        if path.is_symlink():
            raise SystemExit(f"Symbolic link in Legal/{S2ARM_LEGAL}: {path.relative_to(directory)}")
        if path.is_file():
            files[path.relative_to(directory).as_posix()] = path.read_bytes()
    errors = s2arm_notice_errors(files)
    manifest = {} if errors else json.loads(files[S2ARM_NOTICE_MANIFEST])
    if not errors:
        try:
            identity = load_json(app / S2ARM_IDENTITY)
        except ValueError:
            identity = None
        recorded = identity.get("licenses") if isinstance(identity, dict) else None
        source = identity.get("sourceIdentity") if isinstance(identity, dict) else None
        if not isinstance(recorded, dict) or recorded.get("sha256") != hashlib.sha256(
                files[S2ARM_NOTICE_MANIFEST]).hexdigest():
            errors.append(f"{S2ARM_IDENTITY} does not record this {S2ARM_NOTICE_MANIFEST}")
        if not isinstance(source, dict) or source.get("s2arm_commit") != manifest["s2arm"]["commit"]:
            errors.append(f"the notices are not of the engine's S2Arm commit ({S2ARM_IDENTITY})")
    if errors:
        raise SystemExit("S2Arm engine notices: " + "; ".join(errors))
    return manifest


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", type=Path)
    parser.add_argument("--build-number")
    parser.add_argument("--dolphin-sha", required=True)
    parser.add_argument("--validate-only", action="store_true",
                        help="Check source notices without requiring or writing an app bundle")
    args = parser.parse_args()

    if not args.validate_only:
        if args.app is None or args.build_number is None:
            parser.error("--app and --build-number are required when embedding notices")
        app = args.app.resolve()
        if not app.is_dir() or app.suffix != ".app":
            raise SystemExit(f"Expected built .app bundle, got: {app}")

    for name in REQUIRED_LEGAL_FILES:
        path = LEGAL_ASSETS / name
        if not path.is_file() or not path.stat().st_size:
            raise SystemExit(f"Missing or empty legal bundle file: assets/legal/{name}")

    libretro_notices = validate_libretro_notices()
    additional_notices = validate_additional_notices()

    rpcs3 = load_json(ROOT / "build-utils/rpcs3/canonical-source.json")
    armsx2 = load_json(ROOT / "build-utils/armsx2/source.json")

    require_pinned_header(
        LEGAL_ASSETS / "Dolphin-COPYING.txt", args.dolphin_sha
    )
    require_pinned_header(
        LEGAL_ASSETS / "RPCS3-GPL-2.0.txt", rpcs3["upstream_commit"]
    )
    require_pinned_header(
        LEGAL_ASSETS / "ARMSX2-GPL-3.0.txt", armsx2["revision"]
    )
    require_pinned_header(
        LEGAL_ASSETS / "StikJIT-MPL-2.0.txt", "1.9.0"
    )
    for name, folder in (("glslang-LICENSE.txt", "glslang"), ("SPIRV-Cross-Apache-2.0.txt", "SPIRV-Cross")):
        require_pinned_header(LEGAL_ASSETS / name, SHADER_COMPILERS_TAG)
        source = (ROOT / "packages/neo_shader_kit/ios/ThirdParty" / folder / "SOURCE.txt").read_text(encoding="utf-8")
        if not source.startswith(f"{folder} {SHADER_COMPILERS_TAG}\n"):
            raise SystemExit(f"Legal notice {name} does not match the vendored {folder}")

    if args.validate_only:
        collect_source_evidence(ROOT, os.environ.get("GITHUB_SHA", ""))
        # Switch 2 (S2Arm): with --app, an application that carries the S2Arm identity must ship
        # the engine's notices; any other application (and no --app) is validated exactly as before.
        if args.app is not None and (args.app / S2ARM_IDENTITY).is_file():
            notices = validate_s2arm_notices(args.app)
            print(f"Validated the S2Arm engine notices (S2Arm {notices['s2arm']['commit']}) in Legal/{S2ARM_LEGAL}")
        print("Validated all required notices and pinned revisions before compilation")
        return

    source_files, source_evidence = collect_source_evidence(
        ROOT, os.environ.get("GITHUB_SHA", ""), app
    )
    destination = app / "Legal"
    if destination.exists():
        shutil.rmtree(destination)
    destination.mkdir(parents=True)

    copy_file(ROOT / "LICENSE.md", destination / "NeoStation-GPL-3.0.txt")
    copy_file(ROOT / "NOTICE.md", destination / "NeoStation-NOTICE.md")
    copy_file(
        ROOT / "docs/LEGAL_AND_CREDITS.md",
        destination / "LEGAL_AND_CREDITS.md",
    )

    for name in REQUIRED_LEGAL_FILES:
        copy_file(LEGAL_ASSETS / name, destination / name)

    for name in libretro_notices:
        copy_file(LEGAL_ASSETS / "libretro" / name,
                  destination / "Libretro" / name)

    for name, (source, _) in additional_notices.items():
        copy_file(source, destination / name)

    for name, data in source_files.items():
        target = destination / "Sources" / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)

    identity = {
        "schema": 1,
        "build_number": str(args.build_number),
        "host_commit": os.environ.get("GITHUB_SHA", ""),
        "source_repository": "https://github.com/TarbleFR/RewindBox",
        "build_source_evidence_sha256": hashlib.sha256(
            source_files["BUILD_SOURCE_EVIDENCE.json"]
        ).hexdigest(),
        "corresponding_source_status": "reviewed references; unresolved components remain",
        "cocoapods_resolution_status": source_evidence["cocoapods"]["status"],
        "additional_notice_sha256": {
            name: digest for name, (_, digest) in additional_notices.items()
        },
        "dolphin": {
            "repository": "https://github.com/OatmealDome/dolphin-ios",
            "revision": args.dolphin_sha,
            "cir_upstream": {
                "repository": "https://github.com/Provenance-Emu/iCube",
                "revision": "13cb37e214e45c55b57bff1a7c40be30e5218716",
                "license": "GPL-2.0-or-later",
                "authors": "Joseph Mattiello and Provenance-Emu/iCube contributors",
            },
        },
        "rpcs3": {
            "repository": "https://github.com/XITRIX/rpcs3",
            "revision": rpcs3["upstream_commit"],
            "license_note": "Most RPCS3 files: GPL-2.0-only; per-file notices apply",
        },
        "armsx2": {
            "repository": armsx2.get(
                "repository", "https://github.com/ARMSX2/ARMSX2.git"
            ),
            "revision": armsx2["revision"],
        },
        "stikjit": {
            "repository": "https://github.com/StikDebug/StikJIT",
            "version": "1.9.0",
            "license": "MPL-2.0",
        },
        "shader_kit": {
            "glslang": {
                "repository": "https://github.com/KhronosGroup/glslang",
                "tag": SHADER_COMPILERS_TAG,
                "license": "BSD-3-Clause and others (glslang-LICENSE.txt)",
            },
            "spirv_cross": {
                "repository": "https://github.com/KhronosGroup/SPIRV-Cross",
                "tag": SHADER_COMPILERS_TAG,
                "license": "Apache-2.0",
            },
            "catalogs": "slang-catalog.json (libretro/slang-shaders, files downloaded by the player at the pinned "
                        "commit, each under its own license) and dolphin-catalog.json (Dolphin's Sys/Shaders)",
        },
    }
    (destination / "BUILD_SOURCE_IDENTITY.json").write_text(
        json.dumps(identity, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )

    print(f"Embedded legal bundle: {destination}")
    for item in sorted(destination.rglob("*")):
        if item.is_file():
            print(item.relative_to(app))


if __name__ == "__main__":
    main()
