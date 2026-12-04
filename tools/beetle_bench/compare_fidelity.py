#!/usr/bin/env python3
"""Compare Beetle fixture output and direct work guards; not a performance evaluator."""
import sys
from pathlib import Path
import work_counters as wc

def runs(root):
    return {p.name: p for p in Path(root).iterdir() if (p / "work.json").is_file()}

def main():
    if len(sys.argv) != 3:
        print("usage: compare_fidelity.py BASE_RUNS CAND_RUNS", file=sys.stderr)
        return 2
    a, b = runs(sys.argv[1]), runs(sys.argv[2])
    if not a or set(a) != set(b):
        print("FAIL: missing or different workloads")
        return 1
    fails = []
    for name in sorted(a):
        report, ok = wc.compare(a[name], b[name])
        print(name, report)
        if not ok:
            fails.append(name + ": fidelity")
        before, after = wc.derived(wc.load(a[name])), wc.derived(wc.load(b[name]))
        for metric in ("shaded_samples_m", "mem_total_mib"):
            if metric == "mem_total_mib" and not name.endswith("-x16"):
                continue
            if after[metric] > before[metric] + 1e-6:
                fails.append(name + ": " + metric)
    print("GUARD FAIL: " + "; ".join(fails) if fails else "GUARD PASS (host fixture only)")
    return 1 if fails else 0

if __name__ == "__main__":
    raise SystemExit(main())
