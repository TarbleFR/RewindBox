#!/bin/bash
# run_one.sh CORE BIOS RES FRAMES WARMUP OUTDIR [harness args]: one deterministic run (lavapipe).
# BIOS: a stand-in image built by psx/build_bios.sh (installed under the names Beetle looks for, in
# the run's own system folder only). RES: 1, 2, 4, 8 or 16. BB_HARNESS: the compiled rbharness.
# The host hand-off model's parameters come from the RewindBox source (host_model.py).
D=$(cd "$(dirname "$0")" && pwd)
H=${BB_HARNESS:-$D/rbharness}
CORE=$1; BIOS=$2; RES=$3; FRAMES=$4; WARMUP=$5; OUT=$6; shift 6
rm -rf "$OUT"; mkdir -p "$OUT/system" "$OUT/content"
for n in scph5500.bin scph5501.bin scph5502.bin; do cp "$BIOS" "$OUT/system/$n"; done
python3 - "$OUT/content/bench.exe" <<'PY'
import sys
exe = bytearray(0x1000)
exe[0:8] = b'PS-X EXE'
exe[0x10:0x14] = (0x80010000).to_bytes(4, 'little'); exe[0x18:0x1C] = (0x80010000).to_bytes(4, 'little')
exe[0x1C:0x20] = (0x800).to_bytes(4, 'little'); exe[0x30:0x34] = (0x801FFF00).to_bytes(4, 'little')
exe[0x800:0x804] = ((0x02 << 26) | ((0x80010000 >> 2) & 0x3FFFFFF)).to_bytes(4, 'little')
open(sys.argv[1], 'wb').write(bytes(exe))
PY
if [ "$RES" = 1 ]; then RV="1x(native)"; else RV="${RES}x"; fi
HOST=$(python3 "$D/host_model.py" args)
VK_ICD_FILENAMES=${VK_ICD_FILENAMES:-/usr/share/vulkan/icd.d/lvp_icd.json} LP_NUM_THREADS=${LP_NUM_THREADS:-2} \
  timeout ${BB_TIMEOUT:-5400} "$H" "$CORE" "$OUT/content/bench.exe" --frames "$FRAMES" --warmup "$WARMUP" --out "$OUT" \
  $HOST --opt beetle_psx_hw_renderer=hardware_vk --opt "beetle_psx_hw_internal_resolution=$RV" \
  --opt beetle_psx_hw_cpu_dynarec=execute "$@" > "$OUT/stdout.txt" 2>&1
echo "$(basename "$OUT") exit=$? $(python3 "$D/work_counters.py" summary "$OUT" 2>/dev/null | cut -c1-220)"
