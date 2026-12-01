#!/bin/bash
# cpu_profile.sh CORE CONTENT OUTDIR [FRAMES]: instructions executed by the core's CPU side, counted by
# callgrind (valgrind), independent of the host's speed. One lavapipe thread; fragments not counted.
# Compare two cores with `callgrind_annotate --inclusive=yes OUTDIR/callgrind.out | grep RasterizerVulkan`.
# Mesa's shader disk cache changes the program totals between runs (lavapipe compiles or not): compare
# the core's own functions, or set MESA_SHADER_CACHE_DISABLE=true for both runs.
H=${AZB_HARNESS:-$(dirname "$0")/rbharness}
CORE=$1; CONTENT=$2; OUT=$3; FRAMES=${4:-12}
mkdir -p "$OUT"
VK_ICD_FILENAMES=${VK_ICD_FILENAMES:-/usr/share/vulkan/icd.d/lvp_icd.json} LP_NUM_THREADS=1 timeout 7000 \
  valgrind --tool=callgrind --callgrind-out-file="$OUT/callgrind.out" --separate-threads=no \
  "$H" "$CORE" "$CONTENT" --frames "$FRAMES" --warmup $((FRAMES * 2 / 3)) --out "$OUT" --no-fragments \
  --opt citra_resolution_factor=1 --opt citra_graphics_api=Vulkan --opt citra_use_cpu_jit=enabled \
  --opt citra_use_hw_shader=enabled --opt citra_use_shader_jit=enabled \
  --opt citra_use_disk_shader_cache=disabled --opt citra_layout_option=default > "$OUT/stdout.txt" 2>&1
echo "$(basename "$OUT") exit=$? $(grep -o 'Collected : [0-9]*' "$OUT/stdout.txt")"
