#!/bin/bash
# run_one.sh CORE CONTENT RES FRAMES WARMUP OUTDIR [harness args]: one deterministic run (lavapipe).
# AZB_HARNESS: the compiled rbharness (default: next to this script).
H=${AZB_HARNESS:-$(dirname "$0")/rbharness}
CORE=$1; CONTENT=$2; RES=$3; FRAMES=$4; WARMUP=$5; OUT=$6; shift 6
rm -rf "$OUT"; mkdir -p "$OUT"
VK_ICD_FILENAMES=${VK_ICD_FILENAMES:-/usr/share/vulkan/icd.d/lvp_icd.json} LP_NUM_THREADS=${LP_NUM_THREADS:-2} \
  timeout 5400 "$H" "$CORE" "$CONTENT" --frames "$FRAMES" --warmup "$WARMUP" --out "$OUT" \
  --opt citra_resolution_factor="$RES" --opt citra_graphics_api=Vulkan --opt citra_use_cpu_jit=enabled \
  --opt citra_use_hw_shader=enabled --opt citra_use_shader_jit=enabled \
  --opt citra_use_disk_shader_cache=disabled --opt citra_layout_option=default "$@" > "$OUT/stdout.txt" 2>&1
echo "$(basename "$OUT") exit=$? $(python3 "$(dirname "$0")/work_counters.py" summary "$OUT" 2>/dev/null | cut -c1-200)"
