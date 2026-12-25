#!/usr/bin/env python3
"""Publish the December 2026 Pass 2 additive unified cheat delta (:delta202612exp2:).

Focuses on non-PS2 consoles (PS1, GBA, N64, MD):
- Hosted (GPL-3.0): `zoutianxia_cn_202612exp2`
- Origin-only (zero hosted code in v2, byte-for-byte SHA-256 verified recipes):
  * `smoker1_ra_202612exp2` (GBA, N64, MD)
  * `darkphoenix_psx_202612exp2` (PS1)

Preserves 100% of existing v1 and v2 packs byte-for-byte, keeps all withheld
sources (`pokemonfrance`, etc.) excluded with their credits, prunes any
zero-contribution source, enforces `v2/manifest.json.gz < 10.8 MiB`, and syncs
`packages/neo_cheat_catalog/ios/Resources/manifest.json.gz`.
"""
from __future__ import annotations

import argparse
import base64
from collections import Counter, defaultdict
import gzip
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

from unified_catalogue import (  # noqa: E402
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
from unified_formats import PARSERS  # noqa: E402
from unified_reserve import PARSERS as R_PARSERS  # noqa: E402
from unified_extended import PARSERS as E_PARSERS  # noqa: E402
from unified_adapt import PARSERS as A_PARSERS  # noqa: E402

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
DOCS_PATH = ROOT / "docs/CHEAT_CATALOG_SOURCES.md"
MANIFEST_SOFT_CAP = int(10.8 * 1024 * 1024)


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


def build_source_defs(cache: Path, heads: dict, libretro_mapping: dict) -> list[dict]:
    def h(key: str) -> str:
        return heads[key]["sha"]

    defs: list[dict] = []

    def add_if_cached(key: str, entry: dict) -> None:
        p = cache / f"{key}-{h(key)[:10]}.tar.gz"
        if not p.exists() or p.stat().st_size == 0:
            print(f"SKIP (not cached): {key}", flush=True)
            return
        entry["data"] = p.read_bytes()
        defs.append(entry)

    add_if_cached("zoutianxia_cn", {
        "id": "zoutianxia_cn_202612exp2",
        "group": "licensed",
        "verdict": "licence-declared",
        "evidence": f"GPL-3.0 License (zoutianxia/RetroArch-cheats-CN at {h('zoutianxia_cn')[:12]})",
        "name": "zoutianxia RetroArch Cheats CN (Dec 2026 Pass 2)",
        "url": "https://github.com/zoutianxia/RetroArch-cheats-CN",
        "revision": h("zoutianxia_cn"),
        "download_url": f"https://codeload.github.com/zoutianxia/RetroArch-cheats-CN/tar.gz/{h('zoutianxia_cn')}",
        "archive": "tar.gz",
        "members": [{"glob": "*.cht", "format": "retroarch-cht", "system": "psx", "title_from_filename": True}],
        "options": {"identities_by_title": libretro_mapping},
        "license": "GPL-3.0 (zoutianxia/RetroArch-cheats-CN); original cheat authors retained",
        "import_scope": "Delta of genuinely new complete PS1 RetroArch .cht programs, deduplicated globally",
    })
    add_if_cached("smoker1_ra", {
        "id": "smoker1_ra_202612exp2",
        "group": "origin",
        "verdict": "no-licence-evidence",
        "evidence": f"No redistribution licence verified in Smoker1/RetroArch-174-and-above-Cheats at {h('smoker1_ra')[:12]}; published by origin recipe only in v2 (zero hosted code)",
        "name": "Smoker1 RetroArch 1.7.4+ Cheats (Dec 2026 Pass 2)",
        "url": "https://github.com/Smoker1/RetroArch-174-and-above-Cheats",
        "revision": h("smoker1_ra"),
        "download_url": f"https://codeload.github.com/Smoker1/RetroArch-174-and-above-Cheats/tar.gz/{h('smoker1_ra')}",
        "archive": "tar.gz",
        "members": [
            {"glob": "*/FinalBurn Neo/*.cht", "format": "retroarch-cht", "system": "arcade", "title_from_filename": True},
            {"glob": "*/FB Alpha/*.cht", "format": "retroarch-cht", "system": "arcade", "title_from_filename": True},
            {"glob": "*/FB Alpha Official Cheats/*.ini", "format": "fbneo-ini"},
            {"glob": "*/Nintendo 64/*.cht", "format": "retroarch-cht", "system": "n64", "title_from_filename": True},
            {"glob": "*/Gambatte/*.cht", "format": "retroarch-cht", "system": "gb", "title_from_filename": True},
            {"glob": "*/PicoDrive/*.cht", "format": "retroarch-cht", "system": "md", "title_from_filename": True},
            {"glob": "*/Snes9x 2010/*.cht", "format": "retroarch-cht", "system": "snes", "title_from_filename": True},
            {"glob": "*/VBA Next/*.cht", "format": "retroarch-cht", "system": "gba", "title_from_filename": True},
        ],
        "options": {"identities_by_title": libretro_mapping},
        "license": "Unspecified; preserve original author rights and source notices",
        "import_scope": "Delta of complete GBA/N64/MD RetroArch .cht programs; origin-only recipes in v2",
        "stage_tar": True,
    })
    add_if_cached("darkphoenix_psx", {
        "id": "darkphoenix_psx_202612exp2",
        "group": "origin",
        "verdict": "no-licence-evidence",
        "evidence": f"No redistribution licence verified in darkphoenixfox/retroarch_cheats_psx at {h('darkphoenix_psx')[:12]}; published by origin recipe only in v2 (zero hosted code)",
        "name": "darkphoenixfox RetroArch PSX Cheats (Dec 2026 Pass 2)",
        "url": "https://github.com/darkphoenixfox/retroarch_cheats_psx",
        "revision": h("darkphoenix_psx"),
        "download_url": f"https://codeload.github.com/darkphoenixfox/retroarch_cheats_psx/tar.gz/{h('darkphoenix_psx')}",
        "archive": "tar.gz",
        "members": [{"glob": "*/Sony - PlayStation/*.cht", "format": "retroarch-cht", "system": "psx", "title_from_filename": True}],
        "options": {"identities_by_title": libretro_mapping},
        "license": "Unspecified; preserve original author rights and source notices",
        "import_scope": "Delta of complete PS1 RetroArch .cht programs; origin-only recipes in v2",
        "stage_tar": True,
    })
    return defs


def publish(cache: Path, base_ref: str = "HEAD", dry_run: bool = False) -> None:
    heads = json.loads((cache / "heads.json").read_text(encoding="utf-8"))
    # Verify sources.py has exact full 40-char SHAs before publishing!
    for key, sid in (("smoker1_ra", "smoker1_ra_202612exp2"), ("darkphoenix_psx", "darkphoenix_psx_202612exp2")):
        if sid in ORIGINS and ORIGINS[sid]["revision"] != heads[key]["sha"]:
            raise ValueError(f"SHA mismatch for {sid}: sources.py={ORIGINS[sid]['revision']} heads={heads[key]['sha']}")

    lock = json.loads(subprocess.check_output(["git", "show", f"{base_ref}:tools/cheats/unified-sources.json"], cwd=ROOT))
    prev_v1 = json.loads(gzip.decompress(subprocess.check_output(["git", "show", f"{base_ref}:native/cheats/catalogue/manifest.json.gz"], cwd=ROOT)))
    prev_v2 = json.loads(gzip.decompress(subprocess.check_output(["git", "show", f"{base_ref}:native/cheats/catalogue/v2/manifest.json.gz"], cwd=ROOT)))
    register = json.loads(subprocess.check_output(["git", "show", f"{base_ref}:docs/evidence/cheat-source-decision-register-2026-10-28.json"], cwd=ROOT))

    print(f"Baseline ({base_ref}): {prev_v1['totals']['programs']:,} programs, {prev_v1['totals']['identity_groups']:,} groups, {len(prev_v1['games']):,} records, {len(prev_v1['packs'])} packs, {len(prev_v1['sources'])} sources", flush=True)

    existing_gid_pids: dict[str, set[str]] = defaultdict(set)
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
            gset = existing_gid_pids[gid]
            for c in chunk["cheats"]:
                gset.add(c["id"])

    libretro_mapping = load_libretro_mapping()
    source_defs = build_source_defs(cache, heads, libretro_mapping)

    origins_root = cache.parent / "cheats-origins-202612exp2"
    bundles_root = cache.parent / "cheats-bundles-202612exp2"
    origins_root.mkdir(parents=True, exist_ok=True)
    bundles_root.mkdir(parents=True, exist_ok=True)
    origin_locators = {}
    for sd in source_defs:
        if sd["group"] != "origin":
            continue
        dest = origins_root / sd["id"]
        print(f"Staging origin tarball for {sd['id']}...", flush=True)
        stage_origin_tarball(sd["data"], dest)
        origin_locators[sd["id"]] = LOCATE_SOURCES[sd["id"]](dest)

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
                c = review_program(raw, sys_id, SUPPORTED)
                if c["status"] != "available" or c.get("dependencies") or c.get("parameters"):
                    continue
                c["enabled"] = False
                pid = fp(c)
                if pid in existing_gid_pids.get(gid, ()):
                    continue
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
            "publication_scope": "Only complete compatible programs from the documented pinned input.",
        }
        print(f"  [{bucket:8s}] {sid:30s}: +{added_here:6,d} programs (origin_unlocated={origin_unlocated[sid]})", flush=True)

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

    origins_helper = Origins(origins_root, bundles_root)
    new_v1_rows = []
    new_v2_rows_by_id = {}
    licensed_chunks = []
    origin_chunks = []
    part_updates: dict[str, int] = {}
    failed_hydrate_chunks = 0

    for gid, parts in sorted(grouped_parts.items()):
        original_parts = old_groups.get(gid, [])
        offset = len(original_parts)
        valid_parts = []
        for bucket, header, progs, recipes_map in parts:
            number = offset + len(valid_parts) + 1
            total_est = offset + len(parts)
            identifier = sha((gid + ":delta202612exp2:" + str(number)).encode())[:32] if (original_parts or len(parts) > 1) else gid
            assert identifier not in old_rows, f"collision on {identifier}"
            info = {k: v for k, v in header.items() if k not in ("id", "part", "parts")}
            info.update(id=identifier, identity_group=gid, part=number, parts=total_est)
            sources_list = sorted({p["source_id"] for c in progs for p in c["provenance"]})
            chunk_obj = {"schema_version": 1, "game": info, "cheats": progs, "sources": sources_list}
            body = canonical(chunk_obj)
            assert len(body) <= MAX_CHUNK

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
            identifier = sha((gid + ":delta202612exp2:" + str(idx)).encode())[:32] if (original_parts or len(valid_parts) > 1) else gid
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

    active_new_sources = [source_meta_by_id[sd["id"]] for sd in source_defs if source_meta_by_id[sd["id"]]["available_programs"] > 0]
    added_programs = sum(by_system.values())
    print(f"Prepared {len(licensed_chunks):,} licensed chunks + {len(origin_chunks):,} origin chunks, +{added_programs:,} programs across {len(active_new_sources)} active new sources (failed_hydrate={failed_hydrate_chunks})", flush=True)
    if dry_run or not active_new_sources:
        return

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

    flush_licensed(licensed_chunks)

    def flush_origin(batch: list) -> None:
        nonlocal total_new_origin_programs
        if not batch:
            return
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

    flush_origin(origin_chunks)

    retained_v1 = [({**row, "parts": part_updates[row["identity_group"]]} if row["identity_group"] in part_updates else row) for row in prev_v1["games"]]
    retained_v2 = [({**row, "parts": part_updates[row["identity_group"]]} if row["identity_group"] in part_updates else row) for row in prev_v2["games"]]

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
    assert len(v2_packed) < MANIFEST_SOFT_CAP, f"v2 manifest too big: {len(v2_packed)} >= {MANIFEST_SOFT_CAP}"
    assert len(canonical(merged_v2)) < 64 * 1024 * 1024

    (DIRECTORY / "manifest.json.gz").write_bytes(v1_packed)
    (V2_DIR / "manifest.json.gz").write_bytes(v2_packed)
    BUNDLE.write_bytes(v2_packed)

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
    (V2_DIR / "VALIDATION.json").write_text(json.dumps(val_report, indent=2, sort_keys=True) + "\n", encoding="utf-8", newline="\n")

    next_rid = max((s.get("research_id", 0) for s in lock["sources"]), default=100)
    for sd in source_defs:
        if source_meta_by_id[sd["id"]]["available_programs"] <= 0:
            continue
        next_rid += 1
        lock["sources"].append({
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
            "publication": {"enabled": True, "reason": sd["import_scope"]},
            "archive": sd["archive"],
            "members": sd["members"],
        })
    LOCK_PATH.write_text(json.dumps(lock, ensure_ascii=False, indent=2) + "\n", encoding="utf-8", newline="\n")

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
            "maintainer_decision": "keep published (December 2026 Pass 2 unified catalogue expansion; origin-only in v2 for unhosted verdicts)",
        })
        register["summary"][sd["verdict"]]["sources"] += 1
        register["summary"][sd["verdict"]]["programs"] += cnt
    REGISTER_PATH.write_text(json.dumps(register, ensure_ascii=False, indent=1) + "\n", encoding="utf-8", newline="\n")

    existing_doc = DOCS_PATH.read_text(encoding="utf-8")
    marker = "## December 2026 unified catalogue expansion (Pass 2)"
    if marker in existing_doc:
        existing_doc = existing_doc[:existing_doc.index(marker)].rstrip() + "\n"
    lines = [
        "",
        marker,
        "",
        f"Additive Pass 2 delta published from `tools/cheats/publish_delta_202612_exp2.py`: **+{added_programs:,} programs** across **{len(active_new_sources)} new contributing source entries**. "
        f"Total catalogue: **{v2_totals['sources']} sources**, **{v2_totals['programs']:,} programs**, **{v2_totals['identity_groups']:,} identity groups**, **{len(merged_v2['packs'])} packs** (`v2/manifest.json.gz`: {len(v2_packed):,} B).",
        "",
        "Existing v1 and v2 packs remain byte-identical; withheld sources (including `pokemonfrance`) remain excluded with their credits.",
        "",
    ]
    for s in active_new_sources:
        lines.extend([
            f"### {s['name']}",
            "",
            f"- **Source entry:** `{s['id']}`.",
            f"- **Source:** [{s['name']}]({s['url']}).",
            f"- **Recorded rights notice:** {s['license']}",
            f"- **Pinned input revision:** `{s['revision']}`.",
            f"- **Pinned input SHA-256:** `{s['sha256']}`.",
            f"- **Added programs:** {s['available_programs']:,}.",
            f"- **Imported scope:** {s['import_scope']}",
            "",
        ])
    DOCS_PATH.write_text(existing_doc.rstrip() + "\n" + "\n".join(lines), encoding="utf-8", newline="\n")

    print("Running unified_catalogue.validate on v1...", flush=True)
    validate(DIRECTORY)
    print(json.dumps({
        "added_programs": added_programs,
        "added_by_system": dict(sorted(by_system.items())),
        "added_by_source": {s["id"]: s["available_programs"] for s in active_new_sources},
        "new_v1_packs": len(new_v1_packs),
        "new_v2_packs": len(new_v2_packs),
        "new_origin_programs": total_new_origin_programs,
        "v1_manifest_bytes": len(v1_packed),
        "v2_manifest_bytes": len(v2_packed),
        "v2_totals": v2_totals,
    }, indent=2), flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--cache", type=Path, required=True)
    p.add_argument("--base", default="HEAD")
    p.add_argument("--dry-run", action="store_true")
    args = p.parse_args()
    publish(args.cache.resolve(), args.base, args.dry_run)
