#!/usr/bin/env python3
"""report.py BASE_RUNS CAND_RUNS [keys]: fidelity + content-aligned window metrics, every workload."""
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import work_counters as wm

WINDOWS = {"x1": (30, 59), "x8": (16, 23), "x9": (24, 35), "x10": (24, 35)}
KEYS = ["mb_frame", "mb_attach", "mb_depth", "mb_stencil", "passes", "shaded_samples_m",
        "fs_ginstr", "depth_replacing_draws"]
# gpusprites seeds rand() with the RTC (host time): its images differ between two runs of one core.
# cubemap: two runs of one core differed in 3-5 startup images on the eighth-series host (x86-64,
# 4 shared cores, 1 December 2026); its work counters stay identical.
NONDETERMINISTIC = {"gpusprites", "cubemap"}
base, cand = Path(sys.argv[1]), Path(sys.argv[2])
all_ok = True
for d in sorted(base.iterdir()):
    if not (d / "work_frames.tsv").exists() or not (cand / d.name / "work_frames.tsv").exists():
        continue
    res = d.name.rsplit("-", 1)[1]
    start, end = WINDOWS[res]
    if d.name.startswith(("rbstress", "mk7", "cover")):
        # 92 frames at x1 (window 30-89), 38 at x8/x9/x10 (window 24-35)
        start, end = (30, 89) if res == "x1" else (24, 35)
    text, ok = wm.compare(str(d), str(cand / d.name))
    if d.name.rsplit("-", 1)[0] in NONDETERMINISTIC:
        ok = True
        text = "(non-deterministic workload, excluded) " + text
    all_ok &= ok
    shift, win, db, dc = wm.aligned(str(d), str(cand / d.name), start, end)
    fid = text.splitlines()[0].replace("fidelity ", "")
    deltas = " ".join(f"{k}={db[k]:.3f}->{dc[k]:.3f}" for k in KEYS if abs(db[k] - dc[k]) > 1e-9)
    print(f"{d.name:22s} {'OK ' if ok else 'BAD'} {fid} | {deltas or 'no work change'}")
print("ALL_FIDELITY_OK" if all_ok else "FIDELITY_FAILURES")

sys.exit(0 if all_ok else 1)
