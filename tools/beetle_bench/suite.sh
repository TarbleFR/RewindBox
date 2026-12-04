#!/bin/bash
# suite.sh CORE RUNDIR WLDIR [harness args]: the fixed workload set. WLDIR holds w1.bin .. w5.bin built by
# psx/build_bios.sh (1 poly3d, 2 sprites2d, 3 feedback, 4 fmv24, 5 hires480). Every program is run at
# 16x (the objective: 24 frames, window 12-23), at 1x (40 frames, window 20-39) and two at 4x.
# Compare two run dirs with compare_fidelity.py (direct guards and fidelity; no performance score).
# RBH_POISON=1 (adversarial: loads a pass skips become clears to values no game draws) applies to all.
D=$(cd "$(dirname "$0")" && pwd); CORE=$1; R=$2; WL=$3; shift 3; mkdir -p "$R"
one() { "$D/run_one.sh" "$CORE" "$@"; }
for w in 1 2 3 4 5; do one "$WL/w$w.bin" 16 24 12 "$R/w$w-x16" --dump 23 "$@"; done
for w in 1 2 3 4 5; do one "$WL/w$w.bin" 1 40 20 "$R/w$w-x1" --dump 39 "$@"; done
for w in 1 3; do one "$WL/w$w.bin" 4 24 12 "$R/w$w-x4" "$@"; done
