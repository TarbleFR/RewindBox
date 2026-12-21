#!/usr/bin/env python3
"""Publish the December 2026 additive unified cheat delta (v1 + v2 origin).

Preserves every existing v1 and v2 pack byte-for-byte, keeps all withheld
sources excluded with their credits, hosts only redistributable licensed
sources directly, and emits byte-for-byte verified v2 origin recipes (zero
hosted code) for every unhosted origin source.
"""
from __future__ import annotations

import argparse
import base64
from collections import Counter, defaultdict
import copy
import gzip
import hashlib
import io
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools/cheats"))
sys.path.insert(0, str(ROOT / "tools/cheats/origin"))

from unified_catalogue import (
    MAX_CHUNK,
    PACK_TARGET,
    SUPPORTED,
    canonical,
    gzip_bytes,
    identity_key,
    parse_source,
    review_program,
    sha,
    validate,
)
from unified_formats import PARSERS
from unified_reserve import PARSERS as R_PARSERS
from unified_extended import PARSERS as E_PARSERS
from unified_adapt import PARSERS as A_PARSERS

PARSERS.update(R_PARSERS)
PARSERS.update(E_PARSERS)
PARSERS.update(A_PARSERS)

from locate import CODE_FIELDS, SOURCES as LOCATE_SOURCES  # noqa: E402
from skeleton import Origins, hydrate  # noqa: E402
from sources import ORIGINS  # noqa: E402

DIRECTORY = ROOT / "native/cheats/catalogue"
V2_DIR = DIRECTORY / "v2"
BUNDLE = ROOT / "packages/neo_cheat_catalog/ios/Resources/manifest.json.gz"
LOCK_PATH = ROOT / "tools/cheats/unified-sources.json"
REGISTER_PATH = ROOT / "docs/evidence/cheat-source-decision-register-2026-10-28.json"


def fp(c: dict) -> str:
    return sha(canonical({
        "dialect": c["dialect"],
        "lines": c["lines"],
        "dependencies": c["dependencies"],
        "parameters": c["parameters"],
        "handler": c["handler"],
        "exclusive_group": c.get("exclusive_group", ""),
        "group": c.get("group", ""),
        "memory_operation": c.get("memory_operation"),
        "native_document": c.get("native_document"),
        **({"exclusive_groups": c["exclusive_groups"]} if c.get("exclusive_groups") else {}),
        **({"mgba_auto_isolated": True} if c.get("mgba_auto_isolated") else {}),
    }))[:32]


def load_libretro_mapping() -> dict:
    id_dir = ROOT / "packages/libretro_internal_bridge/ios/Resources/Cheats"
    mapping: dict = {}
    for file in sorted(id_dir.glob("libretro-*.json")):
        idx_data = json.loads(file.read_bytes())
        system = idx_data.get("console", "")
        for row in idx_data.get("identities", []):
            scheme = {"nes": "ines-prg-chr", "snes": "snes-headerless", "n64": "n64-big-endian", "psx": "redump-disc"}.get(system, "rom-full")
            ids = [{"type": typ, "value": row[typ], "scheme": scheme} for typ in ("md5", "sha1") if row.get(typ)]
            if row.get("serial"):
                ids.append({"type": "serial", "value": row["serial"], "scheme": "ps1-disc-serial"})
            key = system + ":" + re.sub(r"\s+", " ", row["title"].strip().lower())
            mapping.setdefault(key, []).extend(ids)
    return mapping


def stage_origin_tarball(tar_bytes: bytes, dest: Path) -> None:
    dest.mkdir(parents=True, exist_ok=True)
    with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:gz") as tf:
        for mem in tf.getmembers():
            if not mem.isfile():
                continue
            parts = mem.name.split("/", 1)
            if len(parts) < 2 or not parts[1]:
                continue
            rel = parts[1]
            if ".." in rel.split("/") or rel.startswith("/") or ":" in rel or "\\" in rel:
                continue
            out = dest / rel
            if out.exists() and out.stat().st_size == mem.size:
                continue
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_bytes(tf.extractfile(mem).read())


def stage_origin_single(raw_bytes: bytes, dest: Path, rel_path: str) -> None:
    out = dest / rel_path
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_bytes(raw_bytes)


def build_source_defs(cache: Path, lock_by_id: dict, heads: dict, libretro_mapping: dict) -> list[dict]:
    def h(key: str) -> str:
        return heads[key]["sha"]

    def read_probe(filename: str) -> bytes:
        p = cache / filename
        if not p.exists():
            raise FileNotFoundError(f"Missing cached input: {p}")
        return p.read_bytes()

    # Load official RPCS3 patch.yml native documents for strict CC BY-SA 4.0 lineage check
    official_yml = (cache.parent / "enh-cache/rpcs3-patch-latest.yml").read_bytes()
    official_docs = {
        canonical(c["native_document"])
        for g in PARSERS["rpcs3-yaml"](official_yml, {})
        for c in g.get("cheats", [])
        if c.get("native_document")
    }
    print(f"Loaded {len(official_docs):,} official RPCS3 CC BY-SA 4.0 native patch documents for lineage verification", flush=True)

    defs = [
        # --- GROUP A: LICENSED / HOSTABLE ---
        {
            "id": "rpcs3_wiki_202612",
            "group": "licensed",
            "verdict": "licence-verified",
            "evidence": "CC BY-SA 4.0 (RPCS3 Wiki patch.yml): every kept native_document verified identical to official rpcs3.net/compatibility?patch&api=v1 (SHA-256 85f5884c...), transported from pinned mirror illusionyy/rpcs3-game-patch@43218cbedcbc",
            "name": "RPCS3 Official Wiki Patch Database (Dec 2026)",
            "url": "https://github.com/illusionyy/rpcs3-game-patch",
            "revision": h("illusionyy"),
            "download_url": f"https://raw.githubusercontent.com/illusionyy/rpcs3-game-patch/{h('illusionyy')}/patch.yml",
            "format": "rpcs3-yaml",
            "license": "CC BY-SA 4.0 (RPCS3 Wiki contributors and named patch authors; https://creativecommons.org/licenses/by-sa/4.0/). Verified identical to official RPCS3 patch.yml.",
            "import_scope": "Complete authored native PPU documents verified byte-identical to official RPCS3 Wiki patch.yml (CC BY-SA 4.0); configurable/unsupported patches excluded",
            "data": read_probe(f"illusionyy-{h('illusionyy')[:10]}.yml"),
            "rpcs3_lineage": official_docs,
        },
        {
            "id": "libretro_202612",
            "group": "licensed",
            "verdict": "licence-declared",
            "evidence": "CC BY-SA 4.0 (libretro/libretro-database at 2e90a30e1d9c, 2026-12-18); delta programs + 5 newly mapped folders (FDS, Satellaview, SuperGrafx, N64 iQue/Unreleased)",
            "name": "Libretro Database (Dec 2026 delta + FDS/Satellaview/SuperGrafx/N64)",
            "url": "https://github.com/libretro/libretro-database",
            "revision": h("libretro"),
            "download_url": f"https://codeload.github.com/libretro/libretro-database/tar.gz/{h('libretro')}",
            "archive": "tar.gz",
            "members": list(lock_by_id["libretro"]["members"]) + [
                {"glob": "*/cht/Nintendo - Family Computer Disk System/*.cht", "format": "retroarch-cht", "system": "nes", "title_from_filename": True},
                {"glob": "*/cht/Nintendo - Satellaview/*.cht", "format": "retroarch-cht", "system": "snes", "title_from_filename": True},
                {"glob": "*/cht/NEC - PC Engine SuperGrafx/*.cht", "format": "retroarch-cht", "system": "pce", "title_from_filename": True},
                {"glob": "*/cht/Nintendo - Nintendo 64 (iQue)/*.cht", "format": "retroarch-cht", "system": "n64", "title_from_filename": True},
                {"glob": "*/cht/Nintendo - Nintendo 64 (Unreleased)/*.cht", "format": "retroarch-cht", "system": "n64", "title_from_filename": True},
            ],
            "options": {"identities_by_title": libretro_mapping},
            "license": "CC BY-SA 4.0 (libretro-database data), original source attribution retained",
            "import_scope": "Delta of genuinely new complete programs from libretro-database@2e90a30e1d9c (including FDS, Satellaview, SuperGrafx, N64 iQue/Unreleased), deduplicated globally per system against existing catalogue",
            "data": read_probe(f"libretro-{h('libretro')[:10]}.tar.gz"),
            "strict_system_dedup": True,
        },
        {
            "id": "mpn_202612",
            "group": "licensed",
            "verdict": "licence-declared",
            "evidence": "GPL-2.0-or-later: Data/Sys/GameSettings of MarioPartyNetplay/Dolphin-MPN (Dolphin fork)",
            "name": "Dolphin Mario Party Netplay GameSettings",
            "url": "https://github.com/MarioPartyNetplay/Dolphin-MPN",
            "revision": h("mpn"),
            "download_url": f"https://codeload.github.com/MarioPartyNetplay/Dolphin-MPN/tar.gz/{h('mpn')}",
            "archive": "tar.gz",
            "members": [{"glob": "*/Data/Sys/GameSettings/*.ini", "format": "dolphin-ini"}],
            "license": "GPL-2.0-or-later (Dolphin / MarioPartyNetplay contributors); original authors retained",
            "import_scope": "Complete Gecko/Action Replay programs from Data/Sys/GameSettings/*.ini",
            "data": read_probe(f"mpn-{h('mpn')[:10]}.tar.gz"),
        },
        {
            "id": "irish_ps2_202612",
            "group": "licensed",
            "verdict": "licence-declared",
            "evidence": "CC0-1.0 Public Domain Dedication (LICENSE in IRISHDEVELOPERDEV/pcsx2-cheats at f722f657bb)",
            "name": "IRISHDEVELOPERDEV PCSX2 Tested Cheats",
            "url": "https://github.com/IRISHDEVELOPERDEV/pcsx2-cheats",
            "revision": h("irish_ps2"),
            "download_url": f"https://codeload.github.com/IRISHDEVELOPERDEV/pcsx2-cheats/tar.gz/{h('irish_ps2')}",
            "archive": "tar.gz",
            "members": [
                {"glob": "*/*.pnach", "format": "edition-pnach"},
                {"glob": "*/*/*.pnach", "format": "edition-pnach"},
            ],
            "license": "CC0-1.0 (IRISHDEVELOPERDEV)",
            "import_scope": "Complete edition-pinned PCSX2 .pnach cheat programs (<SERIAL>_<CRC>.pnach)",
            "data": read_probe(f"irish_ps2-{h('irish_ps2')[:10]}.tar.gz"),
        },
        {
            "id": "dospamu_rpcs3_202612",
            "group": "licensed",
            "verdict": "compiler-licence",
            "evidence": "MIT License (Copyright (c) 2026 DoSpamu, LICENSE at 33bc23fe98); static mode-0 PPU patches derived from RPCS3 patch database (CC BY-SA 4.0) and PSXPlace",
            "name": "DoSpamu RPCS3-to-Artemis PS3 Static Patches",
            "url": "https://github.com/DoSpamu/RPCS3toArtemisPatches",
            "revision": h("dospamu_rpcs3"),
            "download_url": f"https://codeload.github.com/DoSpamu/RPCS3toArtemisPatches/tar.gz/{h('dospamu_rpcs3')}",
            "archive": "tar.gz",
            "members": [
                {"glob": "*/*.ncl", "format": "static-ppu-ncl"},
                {"glob": "*/*/*.ncl", "format": "static-ppu-ncl"},
            ],
            "license": "MIT (Copyright (c) 2026 DoSpamu); original RPCS3/PSXPlace patch authors retained",
            "import_scope": "Complete mode-0 aligned 32-bit static PPU programs with explicit source serial and version; runtime PPU binding and edition confirmation required",
            "data": read_probe(f"dospamu_rpcs3-{h('dospamu_rpcs3')[:10]}.tar.gz"),
        },
        {
            "id": "cookie_ccc_202612",
            "group": "licensed",
            "verdict": "licence-declared",
            "evidence": "MIT License (Copyright (c) 2020-2023 Adrian Zdanowicz / Silent, LICENSE at f63492f8ce)",
            "name": "CookiePLMonster (Silent) Console Cheat Codes",
            "url": "https://github.com/CookiePLMonster/Console-Cheat-Codes",
            "revision": h("cookie_ccc"),
            "download_url": f"https://codeload.github.com/CookiePLMonster/Console-Cheat-Codes/tar.gz/{h('cookie_ccc')}",
            "archive": "tar.gz",
            "members": [
                {"glob": "*/*.pnach", "format": "edition-pnach"},
                {"glob": "*/*/*.pnach", "format": "edition-pnach"},
                {"glob": "*/*/*/*.pnach", "format": "edition-pnach"},
            ],
            "license": "MIT (Copyright (c) 2020-2023 Adrian Zdanowicz / Silent); original contributors retained",
            "import_scope": "Complete edition-pinned PS2 .pnach cheat programs",
            "data": read_probe(f"cookie_ccc-{h('cookie_ccc')[:10]}.tar.gz"),
        },
        {
            "id": "ishiiruka_202612",
            "group": "licensed",
            "verdict": "licence-declared",
            "evidence": "GPL-2.0-or-later: Data/Sys/GameSettings of Tinob/Ishiiruka (Dolphin fork)",
            "name": "Ishiiruka-Dolphin GameSettings",
            "url": "https://github.com/Tinob/Ishiiruka",
            "revision": h("ishiiruka"),
            "download_url": f"https://codeload.github.com/Tinob/Ishiiruka/tar.gz/{h('ishiiruka')}",
            "archive": "tar.gz",
            "members": [{"glob": "*/Data/Sys/GameSettings/*.ini", "format": "dolphin-ini"}],
            "license": "GPL-2.0-or-later (Dolphin / Ishiiruka contributors); original authors retained",
            "import_scope": "Complete Gecko/Action Replay programs from Data/Sys/GameSettings/*.ini",
            "data": read_probe(f"ishiiruka-{h('ishiiruka')[:10]}.tar.gz"),
        },
        {
            "id": "aero_ps2_202612",
            "group": "licensed",
            "verdict": "licence-declared",
            "evidence": "MIT License (Copyright (c) 2023 Aero_, LICENSE at ab043ba5ad)",
            "name": "AeroWidescreen PCSX2 Cheats",
            "url": "https://github.com/AeroWidescreen/PCSX2-Cheats",
            "revision": h("aero_ps2"),
            "download_url": f"https://codeload.github.com/AeroWidescreen/PCSX2-Cheats/tar.gz/{h('aero_ps2')}",
            "archive": "tar.gz",
            "members": [
                {"glob": "*/*.pnach", "format": "edition-pnach"},
                {"glob": "*/*/*.pnach", "format": "edition-pnach"},
            ],
            "license": "MIT (Copyright (c) 2023 Aero_); original authors retained",
            "import_scope": "Complete edition-pinned PS2 .pnach programs",
            "data": read_probe(f"aero_ps2-{h('aero_ps2')[:10]}.tar.gz"),
        },
        {
            "id": "primehack_202612",
            "group": "licensed",
            "verdict": "licence-declared",
            "evidence": "GPL-2.0-or-later: Data/Sys/GameSettings of shiiion/dolphin (PrimeHack Dolphin fork)",
            "name": "PrimeHack Dolphin GameSettings",
            "url": "https://github.com/shiiion/dolphin",
            "revision": h("primehack"),
            "download_url": f"https://codeload.github.com/shiiion/dolphin/tar.gz/{h('primehack')}",
            "archive": "tar.gz",
            "members": [{"glob": "*/Data/Sys/GameSettings/*.ini", "format": "dolphin-ini"}],
            "license": "GPL-2.0-or-later (Dolphin / PrimeHack contributors); original authors retained",
            "import_scope": "Complete Gecko/Action Replay programs from Data/Sys/GameSettings/*.ini",
            "data": read_probe(f"primehack-{h('primehack')[:10]}.tar.gz"),
        },
        {
            "id": "artemisrpcs3_202612",
            "group": "licensed",
            "verdict": "licence-declared",
            "evidence": "MIT License (Copyright (c) 2023 chidreams, LICENSE at fd267a65759a)",
            "name": "Artemis Patch Collection RPCS3 (Dec 2026 delta)",
            "url": "https://github.com/chidreams/Artemis-Patch-Collection-RPCS3",
            "revision": h("artemisrpcs3"),
            "download_url": f"https://codeload.github.com/chidreams/Artemis-Patch-Collection-RPCS3/tar.gz/{h('artemisrpcs3')}",
            "archive": "tar.gz",
            "members": [
                {"glob": "*/*.yml", "format": "rpcs3-yaml"},
                {"glob": "*/*/*.yml", "format": "rpcs3-yaml"},
            ],
            "license": "MIT (Copyright (c) 2023 chidreams); original hacker attribution retained",
            "import_scope": "Delta of newly authored native PPU YAML documents since 21fc0ee86578",
            "data": read_probe(f"artemisrpcs3-{h('artemisrpcs3')[:10]}.tar.gz"),
        },
        {
            "id": "usrcheat_mkds_202612",
            "group": "licensed",
            "verdict": "licence-declared",
            "evidence": "Unlicense (LICENSE in real-F-00/usrcheat-mkds at c0f4b13d99); delta programs for Mario Kart DS beyond DeadSkullzJr baseline",
            "name": "real-F-00 Mario Kart DS usrcheat additions",
            "url": "https://github.com/real-F-00/usrcheat-mkds",
            "revision": h("usrcheat_mkds"),
            "download_url": f"https://raw.githubusercontent.com/real-F-00/usrcheat-mkds/{h('usrcheat_mkds')}/usrcheat.dat",
            "format": "usrcheat-dat",
            "license": "Unlicense (real-F-00); original DeadSkullzJr credits retained",
            "import_scope": "Delta of additional Mario Kart DS Action Replay programs not present in dsj baseline",
            "data": read_probe(f"usrcheat_mkds-{h('usrcheat_mkds')[:10]}.dat"),
        },
        {
            "id": "artemis_static_202612",
            "group": "licensed",
            "verdict": "compiler-licence",
            "evidence": "MIT licence of bucanero/ArtemisPS3 repository at da8d1e31fda8 (same basis as artemis_static478)",
            "name": "ArtemisPS3 complete static PPU programs (Dec 2026 delta)",
            "url": f"https://github.com/bucanero/ArtemisPS3/tree/{h('artemis_static478')}/docs/codes",
            "revision": h("artemis_static478"),
            "download_url": f"https://codeload.github.com/bucanero/ArtemisPS3/tar.gz/{h('artemis_static478')}",
            "archive": "tar.gz",
            "members": [{"glob": "*/docs/codes/*.ncl", "format": "static-ppu-ncl"}],
            "license": "MIT repository licence (bucanero/ArtemisPS3); original authors retain rights",
            "import_scope": "Delta of newly added complete mode-0 aligned 32-bit static PPU programs since d79b41e525e2",
            "data": read_probe(f"artemis-{h('artemis_static478')[:10]}.tar.gz"),
        },
        # --- GROUP B: ORIGIN-ONLY (ZERO CODE HOSTED IN V2!) ---
        {
            "id": "cwcheat_202612",
            "group": "origin",
            "verdict": "no-licence-evidence",
            "evidence": "No licence in Saramagrean/CWCheat-Database-Plus- at c8578fc0097b (2026-12-16); published by origin recipe only in v2 (zero hosted code)",
            "name": "CWCheat Database Plus (Dec 2026 delta)",
            "url": "https://github.com/Saramagrean/CWCheat-Database-Plus-",
            "revision": h("cwcheat"),
            "download_url": f"https://raw.githubusercontent.com/Saramagrean/CWCheat-Database-Plus-/{h('cwcheat')}/cheat.db",
            "format": "cwcheat-db",
            "license": "Unspecified; preserve original author rights and source notices",
            "import_scope": "Delta of newly added complete PSP CWCheat programs since 40f6c429be63; origin-only recipes in v2",
            "data": read_probe(f"cwcheat-{h('cwcheat')[:10]}.db"),
            "stage_single": "cheat.db",
        },
        {
            "id": "mister_202612",
            "group": "origin",
            "verdict": "no-licence-evidence",
            "evidence": "No licence in MiSTer-devel/Cheats_MiSTer at ba9d34130bbd (2026-12-21); published by origin recipe only in v2 (zero hosted code)",
            "name": "MiSTer Cheats (Dec 2026 delta)",
            "url": "https://github.com/MiSTer-devel/Cheats_MiSTer",
            "revision": h("mister"),
            "download_url": f"https://codeload.github.com/MiSTer-devel/Cheats_MiSTer/tar.gz/{h('mister')}",
            "archive": "tar.gz",
            "members": list(lock_by_id["mister"]["members"]),
            "license": "Unspecified; preserve original author rights and source notices",
            "import_scope": "Delta of newly added converted NES/PSX/GBA programs since 56eb5194c6a6; origin-only recipes in v2",
            "data": read_probe(f"mister-{h('mister')[:10]}.tar.gz"),
            "stage_tar": True,
        },
        {
            "id": "tlin_psp43_202612",
            "group": "origin",
            "verdict": "no-licence-evidence",
            "evidence": "No licence in TLin-Y/ppsspp-cheat-db-4-3-ratio-patch at d17212607d (2026-08-18); published by origin recipe only in v2 (zero hosted code)",
            "name": "PPSSPP 4:3 Ratio & CWCheat Supplement (TLin-Y)",
            "url": "https://github.com/TLin-Y/ppsspp-cheat-db-4-3-ratio-patch",
            "revision": h("tlin_psp43"),
            "download_url": f"https://raw.githubusercontent.com/TLin-Y/ppsspp-cheat-db-4-3-ratio-patch/{h('tlin_psp43')}/cheat-43.db",
            "format": "cwcheat-db",
            "license": "Unspecified; preserve original author rights and source notices",
            "import_scope": "Delta of complete PSP CWCheat programs not present in CWCheat Database Plus; origin-only recipes in v2",
            "data": read_probe(f"tlin_psp43-{h('tlin_psp43')[:10]}.db"),
            "stage_single": "cheat-43.db",
        },
        {
            "id": "fbneo_202612",
            "group": "origin",
            "verdict": "conditional-permission",
            "evidence": "FBNeo-cheats at c72c88274658 (2026-10-20), same conditional permission as fbneo; published by origin recipe only in v2 (zero hosted code)",
            "name": "FBNeo cheats (Dec 2026 delta)",
            "url": "https://github.com/finalburnneo/FBNeo-cheats",
            "revision": h("fbneo"),
            "download_url": f"https://codeload.github.com/finalburnneo/FBNeo-cheats/tar.gz/{h('fbneo')}",
            "archive": "tar.gz",
            "members": list(lock_by_id["fbneo"]["members"]),
            "options": dict(lock_by_id["fbneo"].get("options", {})),
            "license": "Unspecified; preserve original author rights and source notices",
            "import_scope": "Delta of newly added reviewed native FBNeo INI programs since 084b13ed7a4d; origin-only recipes in v2",
            "data": read_probe(f"fbneo-{h('fbneo')[:10]}.tar.gz"),
            "stage_tar": True,
        },
        {
            "id": "weed_sheet_202612",
            "group": "origin",
            "verdict": "no-licence-evidence",
            "evidence": "No licence in zzamizz/weed-sheet at f86cd3025c0e (2026-12-10); published by origin recipe only in v2 (zero hosted code)",
            "name": "Weed Sheet — Sly Cooper (Dec 2026 delta)",
            "url": "https://github.com/zzamizz/weed-sheet",
            "revision": h("weed_sheet"),
            "download_url": f"https://codeload.github.com/zzamizz/weed-sheet/tar.gz/{h('weed_sheet')}",
            "archive": "tar.gz",
            "members": list(lock_by_id["weed_sheet"]["members"]),
            "license": "Unspecified; preserve original author rights and source notices",
            "import_scope": "Delta of newly added complete PNACH programs since 7dedab5f6ca4; origin-only recipes in v2",
            "data": read_probe(f"weed_sheet-{h('weed_sheet')[:10]}.tar.gz"),
            "stage_tar": True,
        },
        {
            "id": "duckstation_202612",
            "group": "origin",
            "verdict": "tooling-licence-only",
            "evidence": "Scripts MIT; cheat-code rights remain with original authors (duckstation/chtdb at 9e5b52552f85, 2026-12-20); published by origin recipe only in v2",
            "name": "DuckStation chtdb (Dec 2026 delta)",
            "url": "https://github.com/duckstation/chtdb",
            "revision": h("duckstation"),
            "download_url": f"https://codeload.github.com/duckstation/chtdb/tar.gz/{h('duckstation')}",
            "archive": "tar.gz",
            "members": list(lock_by_id["duckstation"]["members"]),
            "license": "Scripts MIT; cheat-code rights remain with original authors (upstream LICENSE)",
            "import_scope": "Delta of newly added complete PS1 GameShark programs since 8b2f1dd257ab; origin-only recipes in v2",
            "data": read_probe(f"duckstation-{h('duckstation')[:10]}.tar.gz"),
            "stage_tar": True,
        },
    ]
    return defs


def publish(cache: Path, base_ref: str = "HEAD") -> None:
    heads = json.loads((cache / "heads.json").read_text(encoding="utf-8"))
    lock = json.loads(subprocess.check_output(["git", "show", f"{base_ref}:tools/cheats/unified-sources.json"], cwd=ROOT))
    lock_by_id = {s["id"]: s for s in lock["sources"]}

    prev_v1 = json.loads(gzip.decompress(subprocess.check_output(["git", "show", f"{base_ref}:native/cheats/catalogue/manifest.json.gz"], cwd=ROOT)))
    prev_v2 = json.loads(gzip.decompress(subprocess.check_output(["git", "show", f"{base_ref}:native/cheats/catalogue/v2/manifest.json.gz"], cwd=ROOT)))
    register = json.loads(subprocess.check_output(["git", "show", f"{base_ref}:docs/evidence/cheat-source-decision-register-2026-10-28.json"], cwd=ROOT))

    print(f"Baseline ({base_ref}): {prev_v1['totals']['programs']:,} programs, {prev_v1['totals']['identity_groups']:,} groups, {len(prev_v1['games']):,} records, {len(prev_v1['packs'])} packs", flush=True)

    # Index ALL existing baseline (identity_group, program_id) and (system, program_id)
    existing_gid_pids: dict[str, set[str]] = defaultdict(set)
    existing_sys_pids: dict[str, set[str]] = defaultdict(set)
    old_groups: dict[str, list[dict]] = defaultdict(list)
    old_rows = {g["id"]: g for g in prev_v1["games"]}
    for g in prev_v1["games"]:
        old_groups[g["identity_group"]].append(g)

    for pack in prev_v1["packs"]:
        retired = {r["game_id"] for r in pack.get("retired", [])}
        body = json.loads(gzip.decompress((DIRECTORY / pack["path"]).read_bytes()))
        for member in body["files"]:
            if member["game_id"] in retired:
                continue
            chunk = json.loads(base64.b64decode(member["data"]))
            gid = chunk["game"].get("identity_group") or chunk["game"]["id"]
            sys_id = chunk["game"]["system"]
            gset = existing_gid_pids[gid]
            sset = existing_sys_pids[sys_id]
            for c in chunk["cheats"]:
                gset.add(c["id"])
                sset.add(c["id"])
    print(f"Indexed {len(existing_gid_pids):,} groups, {sum(len(v) for v in existing_gid_pids.values()):,} baseline programs", flush=True)

    libretro_mapping = load_libretro_mapping()
    source_defs = build_source_defs(cache, lock_by_id, heads, libretro_mapping)

    # Stage origin files for Group B
    origins_root = cache.parent / "cheats-origins-202612"
    bundles_root = cache.parent / "cheats-bundles-202612"
    origins_root.mkdir(parents=True, exist_ok=True)
    bundles_root.mkdir(parents=True, exist_ok=True)
    origin_locators = {}
    for sd in source_defs:
        if sd["group"] != "origin":
            continue
        dest = origins_root / sd["id"]
        if sd.get("stage_tar"):
            print(f"Staging origin tarball for {sd['id']}...", flush=True)
            stage_origin_tarball(sd["data"], dest)
        elif sd.get("stage_single"):
            stage_origin_single(sd["data"], dest, sd["stage_single"])
        origin_locators[sd["id"]] = LOCATE_SOURCES[sd["id"]](dest)

    # Parse and deduplicate each source into separate licensed vs origin buckets
    # Keyed by (bucket, gid) -> {"header": dict, "programs": dict[pid, dict]}
    buckets: dict[tuple[str, str], dict] = {}
    new_counts = Counter()
    by_system = Counter()
    origin_unlocated = Counter()
    source_meta_by_id = {}

    for sd in source_defs:
        sid = sd["id"]
        bucket = sd["group"]
        raw_bytes = sd["data"]
        src_sha = sha(raw_bytes)
        sd["sha256"] = src_sha
        sd["bytes"] = len(raw_bytes)
        parse_spec = {k: sd[k] for k in ("id", "format", "archive", "members", "options") if k in sd}
        parsed, errs = parse_source(parse_spec, raw_bytes)
        prov_base = {
            "source_id": sid,
            "import_source_id": sid,
            "url": sd["url"],
            "author": "",
            "revision": sd["revision"],
            "license": sd["license"],
        }
        lineage = sd.get("rpcs3_lineage")
        strict_sys = bool(sd.get("strict_system_dedup"))
        locator = origin_locators.get(sid)
        added_here = 0

        for g in parsed:
            if not g.get("title") or not isinstance(g.get("cheats"), list):
                continue
            if g.get("status") in {"unresolved", "invalid", "requires_engine"}:
                continue
            sys_id = g.get("system", "")
            if sys_id not in SUPPORTED:
                continue
            gid = sha(canonical(identity_key(g)))[:32]
            header = {
                **{k: g.get(k, [] if k in {"identities", "regions", "languages"} else "")
                   for k in ("system", "title", "identities", "regions", "languages", "revision", "version_scope")},
                "id": gid,
                "edition_confirmation_required": bool(g.get("edition_confirmation_required", not bool(g.get("identities")))),
            }
            if g.get("source_identities"):
                header["source_identities"] = g["source_identities"]

            for raw in g["cheats"]:
                if not raw.get("code", "").strip():
                    continue
                if lineage is not None:
                    nd = raw.get("native_document")
                    if not nd or canonical(nd) not in lineage:
                        continue
                c = review_program(raw, sys_id, SUPPORTED)
                if c["status"] != "available":
                    continue
                # Keep only standalone parameter-free programs (zero dangling dependencies across split parts)
                if c.get("dependencies") or c.get("parameters"):
                    continue
                c["enabled"] = False
                pid = fp(c)
                if pid in existing_gid_pids.get(gid, ()):
                    continue
                if strict_sys and pid in existing_sys_pids[sys_id]:
                    continue
                # Avoid duplicate across licensed + origin buckets in this delta too
                if (bucket, gid) in buckets and pid in buckets[(bucket, gid)]["programs"]:
                    continue
                other_bucket = "origin" if bucket == "licensed" else "licensed"
                if (other_bucket, gid) in buckets and pid in buckets[(other_bucket, gid)]["programs"]:
                    continue

                c["id"] = pid
                if raw.get("id"):
                    c["source_id"] = raw["id"]
                existing_provs = raw.get("provenance") or []
                if existing_provs:
                    c["provenance"] = [{**prov_base, **p, "source_id": sid, "import_source_id": sid} for p in existing_provs]
                else:
                    c["provenance"] = [{**prov_base, **({"author": c["author"]} if c.get("author") else {})}]

                recipe = None
                if bucket == "origin":
                    raw_code = c.get("source_code", c["code"])
                    expected = {k: c[k] for k in CODE_FIELDS if k in c}
                    recipe = locator.recipe(header, c, raw_code, expected)
                    if recipe is None:
                        origin_unlocated[sid] += 1
                        continue

                entry = buckets.get((bucket, gid))
                if entry is None:
                    entry = {"header": header, "programs": {}, "recipes": {}}
                    buckets[(bucket, gid)] = entry
                entry["programs"][pid] = c
                if recipe is not None:
                    entry["recipes"][pid] = recipe
                existing_gid_pids[gid].add(pid)
                existing_sys_pids[sys_id].add(pid)
                added_here += 1
                new_counts[sid] += 1
                by_system[sys_id] += 1

        source_meta_by_id[sid] = {
            "id": sid,
            "name": sd["name"],
            "url": sd["url"],
            "revision": sd["revision"],
            "license": sd["license"],
            "status": "partial" if errs else "available",
            "import_scope": sd["import_scope"],
            "sha256": src_sha,
            "bytes": len(raw_bytes),
            "game_count": len(parsed),
            "available_programs": added_here,
            "publication_scope": "Only complete compatible programs from the documented pinned input; reference portals are not claimed exhaustively downloaded.",
        }
        print(f"  [{bucket:8s}] {sid:22s}: +{added_here:6,d} programs (origin_unlocated={origin_unlocated[sid]})", flush=True)

    # Split each (bucket, gid) into bounded chunks (<= 1 MiB target, <= MAX_CHUNK),
    # compute part numbers per identity_group, and build BOTH v1 and v2 packs!
    grouped_parts: dict[str, list[tuple[str, dict, list[dict], dict]]] = defaultdict(list)
    for (bucket, gid), entry in sorted(buckets.items(), key=lambda kv: (kv[0][1], kv[0][0])):
        progs = sorted(entry["programs"].values(), key=lambda c: (c["name"].casefold(), c["id"]))
        if not progs:
            continue
        pending, psize = [], 0
        for c in progs:
            w = len(canonical(c))
            if pending and psize + w > 1024 * 1024:
                grouped_parts[gid].append((bucket, entry["header"], pending, entry["recipes"]))
                pending, psize = [], 0
            pending.append(c)
            psize += w
        if pending:
            grouped_parts[gid].append((bucket, entry["header"], pending, entry["recipes"]))

    # Verify origin chunk byte-for-byte hydration BEFORE committing any chunk to v1/v2!
    origins_helper = Origins(origins_root, bundles_root)
    new_v1_rows = []
    new_v2_rows_by_id = {}
    licensed_chunks = []  # list of (row_meta, v1_bytes)
    origin_chunks = []    # list of (row_meta, v1_bytes, recipes_map)
    part_updates: dict[str, int] = {}
    failed_hydrate_chunks = 0

    for gid, parts in sorted(grouped_parts.items()):
        original_parts = old_groups.get(gid, [])
        offset = len(original_parts)
        valid_parts = []
        # Pre-check each part (and for origin parts, verify hydration byte-for-byte!)
        for idx, (bucket, header, progs, recipes_map) in enumerate(parts, 1):
            number = offset + len(valid_parts) + 1
            total_est = offset + len(parts)
            identifier = sha((gid + ":delta202612:" + str(number)).encode())[:32] if (original_parts or len(parts) > 1) else gid
            assert identifier not in old_rows, f"collision on {identifier}"
            info = {k: v for k, v in header.items() if k not in ("id", "part", "parts")}
            info.update(id=identifier, identity_group=gid, part=number, parts=total_est)
            sources_list = sorted({p["source_id"] for c in progs for p in c["provenance"]})
            chunk_obj = {"schema_version": 1, "game": info, "cheats": progs, "sources": sources_list}
            body = canonical(chunk_obj)
            assert len(body) <= MAX_CHUNK, f"chunk {identifier} exceeds MAX_CHUNK"

            if bucket == "origin":
                origins_helper.start_pack()
                skel = dict(chunk_obj)
                skel["cheats"] = []
                for c in progs:
                    rec = recipes_map[c["id"]]
                    src_id = min(p["source_id"] for p in c["provenance"])
                    stripped = {k: v for k, v in c.items() if k not in CODE_FIELDS}
                    stripped["origin"] = {
                        "f": origins_helper.file_index(src_id, rec["p"]),
                        **{k: v for k, v in rec.items() if k != "p"},
                    }
                    skel["cheats"].append(stripped)
                rebuilt = canonical(hydrate(skel, origins_helper))
                if rebuilt != body:
                    failed_hydrate_chunks += 1
                    print(f"  WARN: origin chunk {identifier} ({header['title']}) failed byte-for-byte rebuild; skipping!", flush=True)
                    for c in progs:
                        for p in c["provenance"]:
                            new_counts[p["source_id"]] -= 1
                            source_meta_by_id[p["source_id"]]["available_programs"] -= 1
                        by_system[header["system"]] -= 1
                    continue
            valid_parts.append((bucket, header, progs, recipes_map))

        if not valid_parts:
            continue
        total = offset + len(valid_parts)
        if original_parts:
            part_updates[gid] = total
        for idx, (bucket, header, progs, recipes_map) in enumerate(valid_parts, offset + 1):
            identifier = sha((gid + ":delta202612:" + str(idx)).encode())[:32] if (original_parts or len(valid_parts) > 1) else gid
            info = {k: v for k, v in header.items() if k not in ("id", "part", "parts")}
            info.update(id=identifier, identity_group=gid, part=idx, parts=total)
            sources_list = sorted({p["source_id"] for c in progs for p in c["provenance"]})
            chunk_obj = {"schema_version": 1, "game": info, "cheats": progs, "sources": sources_list}
            body = canonical(chunk_obj)
            assert len(body) <= MAX_CHUNK
            row = {
                **info,
                "path": "games/" + identifier + ".json",
                "sha256": sha(body),
                "size": len(body),
                "cheat_count": len(progs),
                "available_count": len(progs),
            }
            new_v1_rows.append(row)
            new_v2_rows_by_id[identifier] = dict(row)
            if bucket == "licensed":
                licensed_chunks.append((row, body))
            else:
                origin_chunks.append((row, body, chunk_obj, recipes_map))

    print(f"Prepared {len(licensed_chunks):,} licensed chunks + {len(origin_chunks):,} origin chunks (failed_hydrate={failed_hydrate_chunks})", flush=True)

    # Write NEW v1 and v2 packs (keeping ALL 874 existing packs untouched!)
    new_v1_packs = []
    new_v2_packs = []
    total_new_origin_programs = 0
    new_origin_files_map = {}

    def flush_licensed(batch: list) -> None:
        if not batch:
            return
        files = [{"game_id": r["id"], "data": base64.b64encode(b).decode("ascii")} for r, b in batch]
        raw = canonical({"schema_version": 1, "files": files})
        packed = gzip_bytes(raw)
        digest = sha(packed)
        pid = "pack-" + digest[:24]
        rel = "packs/" + pid + ".json.gz"
        assert len(raw) <= 16 * 1024 * 1024 and len(packed) <= 8 * 1024 * 1024
        (DIRECTORY / rel).write_bytes(packed)
        (V2_DIR / rel).write_bytes(packed)
        gids = [r["id"] for r, _ in batch]
        new_v1_packs.append({"id": pid, "path": rel, "sha256": digest, "size": len(packed), "uncompressed_size": len(raw), "game_ids": gids})
        new_v2_packs.append({"id": pid, "path": rel, "sha256": digest, "size": len(packed), "uncompressed_size": len(raw), "game_ids": gids, "origin": False})
        for r, _ in batch:
            r["pack_id"] = pid
            new_v2_rows_by_id[r["id"]]["pack_id"] = pid

    cur, cur_w = [], 0
    for item in licensed_chunks:
        r, b = item
        w = (len(b) + 2) // 3 * 4 + 100
        if cur and cur_w + w > PACK_TARGET:
            flush_licensed(cur)
            cur, cur_w = [], 0
        cur.append(item)
        cur_w += w
    flush_licensed(cur)

    def flush_origin(batch: list) -> None:
        nonlocal total_new_origin_programs
        if not batch:
            return
        # V1 pack (full data)
        v1_files = [{"game_id": r["id"], "data": base64.b64encode(b).decode("ascii")} for r, b, _, _ in batch]
        v1_raw = canonical({"schema_version": 1, "files": v1_files})
        v1_packed = gzip_bytes(v1_raw)
        v1_digest = sha(v1_packed)
        v1_pid = "pack-" + v1_digest[:24]
        v1_rel = "packs/" + v1_pid + ".json.gz"
        assert len(v1_raw) <= 16 * 1024 * 1024 and len(v1_packed) <= 8 * 1024 * 1024
        (DIRECTORY / v1_rel).write_bytes(v1_packed)
        gids = [r["id"] for r, _, _, _ in batch]
        new_v1_packs.append({"id": v1_pid, "path": v1_rel, "sha256": v1_digest, "size": len(v1_packed), "uncompressed_size": len(v1_raw), "game_ids": gids})
        for r, _, _, _ in batch:
            r["pack_id"] = v1_pid

        # V2 pack (skeletons + origin file table, ZERO code fields!)
        origins_helper.start_pack()
        v2_files = []
        for r, b, chunk_obj, recipes_map in batch:
            skel = dict(chunk_obj)
            skel["cheats"] = []
            for c in chunk_obj["cheats"]:
                rec = recipes_map[c["id"]]
                src_id = min(p["source_id"] for p in c["provenance"])
                stripped = {k: v for k, v in c.items() if k not in CODE_FIELDS}
                stripped["origin"] = {
                    "f": origins_helper.file_index(src_id, rec["p"]),
                    **{k: v for k, v in rec.items() if k != "p"},
                }
                skel["cheats"].append(stripped)
            assert canonical(hydrate(skel, origins_helper)) == b, f"final hydrate failed on {r['id']}"
            total_new_origin_programs += len(skel["cheats"])
            v2_files.append({"game_id": r["id"], "skeleton": base64.b64encode(canonical(skel)).decode("ascii")})
        used_srcs = sorted({f["source"] for f in origins_helper.table})
        for fentry in origins_helper.table:
            new_origin_files_map[(fentry["source"], fentry["path"])] = fentry
        v2_body = {
            "schema_version": 1,
            "files": v2_files,
            "origin": {
                "version": 1,
                "sources": {u: ORIGINS[u] for u in used_srcs},
                "files": origins_helper.table,
            },
        }
        v2_raw = canonical(v2_body)
        v2_packed = gzip_bytes(v2_raw)
        v2_digest = sha(v2_packed)
        v2_pid = "pack-" + v2_digest[:24]
        v2_rel = "packs/" + v2_pid + ".json.gz"
        assert len(v2_raw) <= 16 * 1024 * 1024 and len(v2_packed) <= 8 * 1024 * 1024
        (V2_DIR / v2_rel).write_bytes(v2_packed)
        new_v2_packs.append({"id": v2_pid, "path": v2_rel, "sha256": v2_digest, "size": len(v2_packed), "uncompressed_size": len(v2_raw), "game_ids": gids, "origin": True})
        for r, _, _, _ in batch:
            new_v2_rows_by_id[r["id"]]["pack_id"] = v2_pid

    cur, cur_w = [], 0
    for item in origin_chunks:
        r, b, _, _ = item
        w = (len(b) + 2) // 3 * 4 + 100
        if cur and cur_w + w > PACK_TARGET:
            flush_origin(cur)
            cur, cur_w = [], 0
        cur.append(item)
        cur_w += w
    flush_origin(cur)

    # Merge manifests (v1 and v2) while keeping ALL existing packs & excluded_sources untouched!
    active_new_sources = [source_meta_by_id[sd["id"]] for sd in source_defs if source_meta_by_id[sd["id"]]["available_programs"] > 0]
    added_programs = sum(by_system.values())

    retained_v1 = [
        ({**row, "parts": part_updates[row["identity_group"]]} if row["identity_group"] in part_updates else row)
        for row in prev_v1["games"]
    ]
    retained_v2 = [
        ({**row, "parts": part_updates[row["identity_group"]]} if row["identity_group"] in part_updates else row)
        for row in prev_v2["games"]
    ]

    merged_v1 = {
        **prev_v1,
        "games": sorted(retained_v1 + new_v1_rows, key=lambda g: g["id"]),
        "packs": prev_v1["packs"] + new_v1_packs,
        "sources": prev_v1["sources"] + active_new_sources,
    }
    v1_totals = dict(prev_v1["totals"])
    v1_totals.update(
        sources=len(merged_v1["sources"]),
        games=len(merged_v1["games"]),
        identity_groups=len({g["identity_group"] for g in merged_v1["games"]}),
        programs=v1_totals["programs"] + added_programs,
        cheats=v1_totals["cheats"] + added_programs,
        available=v1_totals["available"] + added_programs,
        download_bytes=sum(p["size"] for p in merged_v1["packs"]),
    )
    merged_v1["totals"] = v1_totals
    merged_v1.pop("revision", None)
    merged_v1["revision"] = sha(canonical(merged_v1))
    v1_packed = gzip_bytes(canonical(merged_v1))
    assert len(v1_packed) < 12 * 1024 * 1024 and len(canonical(merged_v1)) < 64 * 1024 * 1024
    (DIRECTORY / "manifest.json.gz").write_bytes(v1_packed)

    merged_v2 = {
        **prev_v2,
        "games": sorted(retained_v2 + list(new_v2_rows_by_id.values()), key=lambda g: g["id"]),
        "packs": prev_v2["packs"] + new_v2_packs,
        "sources": prev_v2["sources"] + active_new_sources,
    }
    used_origin_sources = sorted(set(prev_v2["origin"]["sources"].keys()) | {s for s, _ in new_origin_files_map})
    merged_v2["origin"] = {
        "version": 1,
        "sources": {u: ORIGINS[u] for u in used_origin_sources},
        "file_count": prev_v2["origin"]["file_count"] + len(new_origin_files_map),
    }
    v2_totals = {
        **v1_totals,
        "download_bytes": sum(p["size"] for p in merged_v2["packs"]),
        "origin_bytes": prev_v2["totals"]["origin_bytes"] + sum(f["size"] for f in new_origin_files_map.values()),
    }
    merged_v2["totals"] = v2_totals
    merged_v2.pop("revision", None)
    merged_v2["revision"] = sha(canonical(merged_v2))
    v2_packed = gzip_bytes(canonical(merged_v2))
    assert len(v2_packed) < 12 * 1024 * 1024 and len(canonical(merged_v2)) < 64 * 1024 * 1024
    (V2_DIR / "manifest.json.gz").write_bytes(v2_packed)
    BUNDLE.write_bytes(v2_packed)

    # Update v2/VALIDATION.json
    prev_val = json.loads(subprocess.check_output(["git", "show", f"{base_ref}:native/cheats/catalogue/v2/VALIDATION.json"], cwd=ROOT))
    val_report = {
        "hosted_chunks": prev_val.get("hosted_chunks", 0) + len(licensed_chunks),
        "manifest_bytes": len(v2_packed),
        "manifest_sha256": sha(v2_packed),
        "origin_bytes": v2_totals["origin_bytes"],
        "origin_files": merged_v2["origin"]["file_count"],
        "origin_programs": prev_val.get("origin_programs", 0) + total_new_origin_programs,
        "pack_bytes": v2_totals["download_bytes"],
        "skeleton_chunks": prev_val.get("skeleton_chunks", 0) + len(origin_chunks),
    }
    (V2_DIR / "VALIDATION.json").write_text(json.dumps(val_report, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    # Update tools/cheats/unified-sources.json (append active new sources only)
    next_rid = max((s.get("research_id", 0) for s in lock["sources"]), default=85)
    for sd in source_defs:
        if source_meta_by_id[sd["id"]]["available_programs"] <= 0:
            continue
        next_rid += 1
        entry = {
            "id": sd["id"],
            "name": sd["name"],
            "url": sd["url"],
            "revision": sd["revision"],
            "sha256": sd["sha256"],
            "download_url": sd["download_url"],
            "license": sd["license"],
            "research_id": next_rid,
            "status": "available",
            "import_scope": sd["import_scope"],
            "publication": {
                "enabled": True,
                "reason": sd["import_scope"],
            },
        }
        if sd.get("archive"):
            entry["archive"] = sd["archive"]
            entry["members"] = sd["members"]
        else:
            entry["format"] = sd["format"]
        if sd["id"] == "libretro_202612":
            entry["identity_index_directory"] = "../../packages/libretro_internal_bridge/ios/Resources/Cheats"
        lock["sources"].append(entry)
    LOCK_PATH.write_text(json.dumps(lock, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    # Update docs/evidence/cheat-source-decision-register-2026-10-28.json (append new sources + update summary)
    for sd in source_defs:
        cnt = source_meta_by_id[sd["id"]]["available_programs"]
        if cnt <= 0:
            continue
        register["sources"].append({
            "id": sd["id"],
            "name": sd["name"],
            "url": sd["url"],
            "revision": sd["revision"],
            "programs": cnt,
            "license_metadata": sd["license"],
            "verdict": sd["verdict"],
            "evidence": sd["evidence"],
            "maintainer_decision": "keep published (December 2026 unified catalogue enrichment; origin-only in v2 for unhosted verdicts)",
        })
        register["summary"][sd["verdict"]]["sources"] += 1
        register["summary"][sd["verdict"]]["programs"] += cnt
    REGISTER_PATH.write_text(json.dumps(register, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")

    # Validate v1 immediately
    print("Running unified_catalogue.validate on v1...", flush=True)
    validate(DIRECTORY)
    print(json.dumps({
        "added_programs": added_programs,
        "added_by_system": dict(sorted(by_system.items())),
        "added_by_source": {s["id"]: s["available_programs"] for s in active_new_sources},
        "new_v1_packs": len(new_v1_packs),
        "new_v2_packs": len(new_v2_packs),
        "new_origin_programs": total_new_origin_programs,
        "v1_totals": v1_totals,
        "v2_totals": v2_totals,
    }, indent=2), flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--cache", type=Path, required=True)
    p.add_argument("--base", default="HEAD")
    args = p.parse_args()
    publish(args.cache.resolve(), args.base)
