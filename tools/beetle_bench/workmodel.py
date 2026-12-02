#!/usr/bin/env python3
"""Work model of the Beetle PSX HW harness (RewindBox): reads work.json files written by rbharness.

  workmodel.py summary RUN_DIR             -> one line of derived metrics
  workmodel.py compare BASE_DIR CAND_DIR   -> fidelity (frame/audio hashes) and metric deltas

The metrics are counts of work, not times. The projection to an A18 Pro reuses the constants fixed
for the Azahar bench on 30 November 2026 (tools/azahar_bench/workmodel.py, PROJECTION), unchanged,
plus the bytes RewindBox's Vulkan -> Metal hand-off moves (handoff_bytes, model in rbharness and
host_model.py). It orders candidates; it does not measure an iPhone.
"""
import json
import sys
from pathlib import Path

MB = 1e6
MIB = 1024 * 1024

# Identical to tools/azahar_bench/workmodel.py (fixed before any Azahar experiment, 30 Nov 2026).
PROJECTION = {
    "bytes_per_ms": 45e9 / 1e3,
    "spirv_instr_per_ms": 6 * 128 * 1.4e9 / 1e3,
    "ms_per_pass": 0.015,
}


def load(run):
    return json.loads((Path(run) / "work.json").read_text())


def derived(w):
    gpu_bytes = (w["att_load_bytes"] + w["att_store_bytes"] + w["blit_bytes"] + w["copy_bytes"]
                 + w["clear_bytes"] + w["upload_bytes"] + w["download_bytes"]
                 + w["buffer_copy_bytes"] + w.get("pass_blit_read_bytes", 0))
    handoff = w.get("handoff_bytes", 0)
    bytes_total = gpu_bytes + handoff
    p = PROJECTION
    d = {
        "mb_frame": bytes_total / MB,
        "mb_core": gpu_bytes / MB,
        "mb_handoff": handoff / MB,
        "mb_attach": (w["att_load_bytes"] + w["att_store_bytes"]) / MB,
        "mb_transfer": (w["blit_bytes"] + w["copy_bytes"] + w["clear_bytes"]
                        + w.get("pass_blit_read_bytes", 0)) / MB,
        "mb_upload": w["upload_bytes"] / MB,
        "passes": w["passes"],
        "barriers": w["barriers"],
        "submits": w["submits"],
        "draws": w["draws"],
        "dispatches": w["dispatches"],
        "shaded_ms": w["shaded"] / MB,
        "fs_ginstr": w["fs_instr_executed"] / 1e9,
        "images_created": w["images_created"],
        "mb_images_created": w["image_bytes_created"] / MB,
        "allocs": w["allocations"],
        "mb_alloc": w["alloc_bytes"] / MB,
        "desc_writes": w["desc_writes"],
        "direct": w.get("handoff_direct", 0),
        "copied": w.get("handoff_copied", 0),
        "mem_peak_mib": w.get("mem_peak_bytes", 0) / MIB,
        "mem_end_mib": w.get("mem_end_bytes", 0) / MIB,
        "host_copy_mib": w.get("host_copy_mem_peak_bytes", 0) / MIB,
        "host_copy_end_mib": w.get("host_copy_mem_end_bytes", 0) / MIB,
    }
    # proj_ms: memory traffic and passes only. The ALU term of the Azahar model is reported apart
    # (alu_static_ms) and kept out: rbharness counts a fragment shader's executed instructions
    # statically (every branch of the entry point and its callees), and Beetle draws with
    # ubershaders selected by specialization constants, so that count overstates its fragment work
    # by orders of magnitude. Fragment work is guarded by shaded_ms (samples shaded, counted by
    # occlusion queries), which does not depend on shader size.
    d["proj_core_ms"] = gpu_bytes / p["bytes_per_ms"] + w["passes"] * p["ms_per_pass"]
    d["proj_handoff_ms"] = handoff / p["bytes_per_ms"]
    d["proj_ms"] = d["proj_core_ms"] + d["proj_handoff_ms"]
    d["alu_static_ms"] = w["fs_instr_executed"] / p["spirv_instr_per_ms"]
    d["mem_total_mib"] = d["mem_end_mib"] + d["host_copy_end_mib"]
    return d


def frames(run):
    rows = []
    for line in (Path(run) / "frames.tsv").read_text().splitlines()[1:]:
        f = line.split("\t")
        rows.append({"frame": int(f[0]), "w": f[1], "h": f[2], "img": f[3], "aud": f[4],
                     "rgb": f[5] if len(f) > 5 else f[3], "fmt": f[6] if len(f) > 6 else "?"})
    return rows


KEYS = ["proj_ms", "proj_core_ms", "proj_handoff_ms", "alu_static_ms", "mb_frame", "mb_core", "mb_handoff", "mb_attach",
        "mb_transfer", "passes", "barriers", "submits", "draws", "dispatches", "shaded_ms", "fs_ginstr",
        "images_created", "mb_images_created", "allocs", "mb_alloc", "desc_writes", "direct", "copied",
        "mem_peak_mib", "mem_end_mib", "host_copy_mib", "host_copy_end_mib", "mem_total_mib"]


def summary(run):
    d = derived(load(run))
    return " ".join(f"{k}={d[k]:.3f}" for k in KEYS)


def compare(base, cand):
    """Fidelity: every frame's decoded RGB picture and audio identical (and the size); raw image
    bytes are reported separately (a format change with the same picture is not a failure)."""
    fb, fc = frames(base), frames(cand)
    n = min(len(fb), len(fc))
    bad_rgb = [fb[i]["frame"] for i in range(n) if fb[i]["rgb"] != fc[i]["rgb"] or fb[i]["w"] != fc[i]["w"]
               or fb[i]["h"] != fc[i]["h"]]
    bad_aud = [fb[i]["frame"] for i in range(n) if fb[i]["aud"] != fc[i]["aud"]]
    raw = sum(1 for i in range(n) if fb[i]["img"] != fc[i]["img"])
    ok = not bad_rgb and not bad_aud and len(fb) == len(fc)
    text = (f"fidelity frames={n}/{len(fb)} rgb_diff={len(bad_rgb)} audio_diff={len(bad_aud)} raw_diff={raw}"
            + (f" first_rgb={bad_rgb[0]}" if bad_rgb else "") + (f" first_audio={bad_aud[0]}" if bad_aud else ""))
    db, dc = derived(load(base)), derived(load(cand))
    text += "\n" + " ".join(f"{k}={db[k]:.3f}->{dc[k]:.3f}" for k in KEYS if abs(db[k] - dc[k]) > 1e-9)
    return text, ok


if __name__ == "__main__":
    if sys.argv[1] == "summary":
        print(summary(sys.argv[2]))
    elif sys.argv[1] == "compare":
        t, ok = compare(sys.argv[2], sys.argv[3])
        print(t)
        sys.exit(0 if ok else 1)
