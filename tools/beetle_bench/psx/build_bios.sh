#!/bin/bash
# build_bios.sh WORKLOAD OUT.bin : one bench program as a 512 KiB stand-in BIOS image (never a
# console's BIOS). mipsel-linux-gnu-gcc (Ubuntu gcc-mipsel-linux-gnu) for the R3000A: MIPS I, no FPU.
set -e
D=$(cd "$(dirname "$0")" && pwd); W=$1; OUT=$2; T=$(mktemp -d)
CFLAGS="-march=r3000 -mabi=32 -msoft-float -mno-abicalls -fno-pic -G0 -O2 -ffreestanding -fno-builtin \
  -nostdlib -mno-check-zero-division -fno-asynchronous-unwind-tables -fno-stack-protector -Wall"
mipsel-linux-gnu-gcc $CFLAGS -DWORKLOAD="$W" -c "$D/workloads.c" -o "$T/w.o"
mipsel-linux-gnu-gcc $CFLAGS -c "$D/crt0.S" -o "$T/crt0.o"
mipsel-linux-gnu-ld -T "$D/link.ld" -o "$T/w.elf" "$T/crt0.o" "$T/w.o"
mipsel-linux-gnu-objcopy -O binary "$T/w.elf" "$T/w.bin"
python3 - "$T/w.bin" "$OUT" <<'PY'
import sys
b = open(sys.argv[1], 'rb').read()
assert len(b) <= 0x80000, len(b)
open(sys.argv[2], 'wb').write(b + bytes(0x80000 - len(b)))
PY
rm -rf "$T"
