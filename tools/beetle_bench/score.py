#!/usr/bin/env python3
"""score.py [BASE_RUNS] CAND_RUNS: AutoResearch metric and guards of the Beetle bench.

Metric (lower is better): proj16_ms, the mean over the five workloads at 16x of proj_ms (memory traffic
of the core and of RewindBox's hand-off at 45 GB/s, plus 0.015 ms per render pass: workmodel.py).
Guards against BASE (all must hold):
  fidelity  every frame of every run: decoded RGB picture, size and audio identical
  shaded    samples shaded (shaded_ms) not higher in any run (fragment work)
  memory    mem_total_mib (Vulkan memory at the end + steady host copy memory) not higher at 16x
  native    proj_ms at 1x not higher in any run
Prints `METRIC <value>` and `GUARD PASS|FAIL <reasons>`.
"""
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import workmodel as wm

EPS = 1e-6


def runs(d):
    return {p.name: p for p in sorted(Path(d).iterdir()) if (p / "work.json").exists()}


def metric(d):
    r = runs(d)
    vals = [wm.derived(wm.load(r[f"w{w}-x16"]))["proj_ms"] for w in range(1, 6)]
    return sum(vals) / len(vals), vals


def main():
    if len(sys.argv) == 2:
        m, vals = metric(sys.argv[1])
        print("per-workload x16 proj_ms: " + " ".join(f"{v:.3f}" for v in vals))
        print(f"METRIC {m:.4f}")
        return 0
    base, cand = runs(sys.argv[1]), runs(sys.argv[2])
    fails = []
    for name, b in base.items():
        c = cand.get(name)
        if c is None:
            fails.append(f"{name}: missing")
            continue
        text, ok = wm.compare(str(b), str(c))
        if not ok:
            fails.append(f"{name}: {text.splitlines()[0]}")
        db, dc = wm.derived(wm.load(b)), wm.derived(wm.load(c))
        if dc["shaded_ms"] > db["shaded_ms"] + EPS:
            fails.append(f"{name}: shaded {db['shaded_ms']:.3f}->{dc['shaded_ms']:.3f}")
        if name.endswith("-x16") and dc["mem_total_mib"] > db["mem_total_mib"] + EPS:
            fails.append(f"{name}: memory {db['mem_total_mib']:.1f}->{dc['mem_total_mib']:.1f} MiB")
        if name.endswith("-x1") and dc["proj_ms"] > db["proj_ms"] + EPS:
            fails.append(f"{name}: x1 proj_ms {db['proj_ms']:.4f}->{dc['proj_ms']:.4f}")
    mb, vb = metric(sys.argv[1])
    mc, vc = metric(sys.argv[2])
    print("per-workload x16 proj_ms: " + " ".join(f"{a:.3f}->{b:.3f}" for a, b in zip(vb, vc)))
    for name in sorted(base):
        if name in cand:
            db, dc = wm.derived(wm.load(base[name])), wm.derived(wm.load(cand[name]))
            print(f"  {name:10s} proj {db['proj_ms']:8.3f}->{dc['proj_ms']:8.3f}  mem {db['mem_total_mib']:7.1f}->"
                  f"{dc['mem_total_mib']:7.1f}  handoff {db['mb_handoff']:7.1f}->{dc['mb_handoff']:7.1f} MB  "
                  f"imgs {db['images_created']:.2f}->{dc['images_created']:.2f}  passes {db['passes']:.2f}->{dc['passes']:.2f}")
    print(f"METRIC {mc:.4f} (base {mb:.4f}, {100 * (mc - mb) / mb:+.2f} %)")
    print("GUARD " + ("PASS" if not fails else "FAIL " + " | ".join(fails)))
    return 0 if not fails else 1


if __name__ == "__main__":
    sys.exit(main())
