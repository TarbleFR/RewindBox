#!/usr/bin/env python3
"""Work model of the Azahar harness (RewindBox): reads work.json files written by rbharness.

  workmodel.py summary RUN_DIR             -> one line of derived metrics
  workmodel.py compare BASE_DIR CAND_DIR   -> fidelity (frame/audio hashes) and metric deltas

The metrics are counts of work, not times. The projection to an A18 Pro is a model with fixed,
documented constants (PROJECTION below); it orders candidates, it does not measure them.
"""
import json
import sys
from pathlib import Path

MB = 1e6

# Fixed before any experiment (30 November 2026). A18 Pro: LPDDR5X-7500 on a 64-bit bus is
# 60 GB/s peak; a GPU stream of tile loads/stores is taken at 75 % of it. ALU: 6 GPU cores x
# 128 FP32 lanes x ~1.4 GHz; one SPIR-V instruction of a PICA fragment shader is counted as one
# lane-operation (MSL compiles to fewer or more: an ordering constant, not a cycle count).
PROJECTION = {
    "bytes_per_ms": 45e9 / 1e3,
    "spirv_instr_per_ms": 6 * 128 * 1.4e9 / 1e3,
    "ms_per_pass": 0.015,  # encoder setup and tile flush per render pass (assumed)
}


def load(run):
    w = json.loads((Path(run) / "work.json").read_text())
    return w


def derived(w):
    bytes_total = (w["att_load_bytes"] + w["att_store_bytes"] + w["blit_bytes"] + w["copy_bytes"]
                   + w["clear_bytes"] + w["upload_bytes"] + w["download_bytes"]
                   + w["buffer_copy_bytes"] + w.get("pass_blit_read_bytes", 0))
    d = {
        "mb_frame": bytes_total / MB,
        "mb_attach": (w["att_load_bytes"] + w["att_store_bytes"]) / MB,
        "mb_depth": (w["depth_load_bytes"] + w["depth_store_bytes"]) / MB,
        "mb_stencil": w["stencil_bytes"] / MB,
        "mb_comp": w.get("comp_bytes", 0) / MB,
        "mb_transfer": (w["blit_bytes"] + w["copy_bytes"] + w["clear_bytes"]
                        + w.get("pass_blit_read_bytes", 0)) / MB,
        "pass_blits": w.get("pass_blit_draws", 0),
        "passes": w["passes"],
        "barriers": w["barriers"],
        "submits": w["submits"],
        "draws": w["draws"],
        "raster_ms": w["raster_samples"] / MB,
        "shaded_ms": w["shaded"] / MB,
        "shaded_ideal_ms": w["shaded_ideal"] / MB,
        "fs_ginstr": w["fs_instr_executed"] / 1e9,
        "fs_samples_m": w["fs_samples_executed"] / MB,
        "depth_replacing_draws": w["draws_depth_replacing"],
        "allocs": w["allocations"],
        "images_created": w["images_created"],
        "pipelines": w["pipelines"],
    }
    p = PROJECTION
    d["proj_ms"] = (bytes_total / p["bytes_per_ms"] + w["fs_instr_executed"] / p["spirv_instr_per_ms"]
                    + w["passes"] * p["ms_per_pass"])
    d["proj_bw_ms"] = bytes_total / p["bytes_per_ms"]
    d["proj_alu_ms"] = w["fs_instr_executed"] / p["spirv_instr_per_ms"]
    return d


def frames(run):
    rows = []
    for line in (Path(run) / "frames.tsv").read_text().splitlines()[1:]:
        f, wd, ht, img, aud = line.split("\t")
        rows.append((int(f), wd, ht, img, aud))
    return rows


def summary(run):
    d = derived(load(run))
    keys = ["proj_ms", "mb_frame", "mb_attach", "mb_depth", "mb_stencil", "mb_comp", "mb_transfer",
            "passes", "barriers", "submits", "draws", "raster_ms", "shaded_ms", "shaded_ideal_ms",
            "fs_ginstr", "depth_replacing_draws", "allocs", "images_created", "pipelines"]
    return " ".join(f"{k}={d[k]:.3f}" for k in keys)


def best_shift(fb, fc):
    """Shift with the fewest image mismatches over frames >= 3 (ties: the smallest |shift|)."""
    best = None
    for shift in range(-3, 4):
        pairs = [(fb[i], fc[i + shift]) for i in range(3, len(fb)) if 3 <= i + shift < len(fc)]
        if len(pairs) < len(fb) - 6:
            continue
        bad = sum(1 for b, c in pairs if b[3] != c[3])
        key = (bad, abs(shift))
        if best is None or key < best[0]:
            best = (key, shift)
    return best[1] if best else 0


def compare(base, cand):
    # The guest program's first frame lands on the first or the second retro_run depending on host
    # timing at boot (measured: two runs of one core differ by exactly one frame). Frames are
    # therefore aligned on the shift (-3..3) that matches most images; frames 0-2 (boot, not stable
    # between two runs of one core) are never compared.
    fb, fc = frames(base), frames(cand)
    shift = best_shift(fb, fc)
    pairs = [(fb[i], fc[i + shift]) for i in range(3, len(fb)) if 3 <= i + shift < len(fc)]
    img_diff = [b[0] for b, c in pairs if b[3] != c[3]]
    aud_diff = [b[0] for b, c in pairs if b[4] != c[4]]
    db, dc = derived(load(base)), derived(load(cand))
    out = [f"fidelity frames={len(pairs)} shift={shift} image_mismatch={len(img_diff)}"
           f"{(' first=' + str(img_diff[0])) if img_diff else ''} audio_mismatch={len(aud_diff)}"]
    for k in db:
        if db[k] != dc[k]:
            rel = (dc[k] - db[k]) / db[k] * 100 if db[k] else float("inf")
            out.append(f"  {k}: {db[k]:.4f} -> {dc[k]:.4f} ({rel:+.2f} %)")
    return "\n".join(out), (not img_diff and not aud_diff and len(pairs) >= len(fb) - 6)


def per_frame(run):
    path = Path(run) / "work_frames.tsv"
    lines = path.read_text().splitlines()
    names = lines[0].split("\t")[1:]
    rows = {}
    for line in lines[1:]:
        cols = line.split("\t")
        rows[int(cols[0])] = dict(zip(names, map(int, cols[1:])))
    return rows


def window_average(rows, frames_):
    keys = rows[frames_[0]].keys()
    n = len(frames_)
    return {k: sum(rows[f][k] for f in frames_) / n for k in keys}


def aligned(base, cand, start, end):
    """Metrics of both runs averaged over the same content frames [start, end] of `base`."""
    fb, fc = frames(base), frames(cand)
    shift = best_shift(fb, fc)
    rb, rc = per_frame(base), per_frame(cand)
    win = [f for f in range(start, end + 1) if f in rb and f + shift in rc]
    db = derived(window_average(rb, win))
    dc = derived(window_average(rc, [f + shift for f in win]))
    return shift, win, db, dc


if __name__ == "__main__":
    if sys.argv[1] == "summary":
        print(summary(sys.argv[2]))
    elif sys.argv[1] == "compare":
        text, ok = compare(sys.argv[2], sys.argv[3])
        print(text)
        sys.exit(0 if ok else 1)
    elif sys.argv[1] == "aligned":
        shift, win, db, dc = aligned(sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5]))
        print(f"shift={shift} window={win[0]}..{win[-1]} ({len(win)} frames)")
        for k in db:
            if db[k] != dc[k]:
                rel = (dc[k] - db[k]) / db[k] * 100 if db[k] else float("inf")
                print(f"  {k}: {db[k]:.4f} -> {dc[k]:.4f} ({rel:+.2f} %)")
    elif sys.argv[1] == "metric":
        # Primary metric of the loop: projected ms per frame (lower is better).
        print(f"{derived(load(sys.argv[2]))['proj_ms']:.4f}")
