#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build the stage-6 B programs (bench/): for the RV32 reference core
# (RV32I, -O2, a 64 KiB image as 32-bit hex words for $readmemh) and for the
# host, whose printed checksum is the expected answer.
# Output: target/bench/NAME.hex, NAME.dis, NAME.expect.
# A NAME ending in -pf is bench/NAME-without-pf.c built with -DPREFETCH (the
# prefetch hints of docs/structured-memory.md); one ending in -amac is built
# with -DPREFETCH -DAMAC; one ending in -walk with -DWALK (the walker, S1).
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=target/bench
mkdir -p "$OUT"
PROGS=${PROGS:-sort hash parse}
CC=${CC:-riscv64-unknown-elf-gcc}
CFLAGS="-march=rv32i -mabi=ilp32 -O2 -ffreestanding -fno-builtin -nostdlib -nostartfiles"
for p in $PROGS; do
    src=$p
    extra=""
    case $p in
    *-pf) src=${p%-pf}; extra="-DPREFETCH" ;;
    *-amac) src=${p%-amac}; extra="-DPREFETCH -DAMAC" ;;
    *-walk) src=${p%-walk}; extra="-DWALK" ;;
    esac
    $CC $CFLAGS $extra -T bench/link.ld -o "$OUT/$p.elf" bench/crt0.S "bench/$src.c" -lgcc
    riscv64-unknown-elf-objdump -d "$OUT/$p.elf" >"$OUT/$p.dis"
    riscv64-unknown-elf-objcopy -O binary "$OUT/$p.elf" "$OUT/$p.bin"
    python3 - "$OUT/$p.bin" "$OUT/$p.hex" <<'EOF'
import struct, sys
b = open(sys.argv[1], "rb").read()
b += bytes(-len(b) % 4)
with open(sys.argv[2], "w") as f:
    for i in range(0, len(b), 4):
        f.write("%08x\n" % struct.unpack("<I", b[i:i + 4])[0])
EOF
    gcc -O2 -DHOST $extra -o "$OUT/$p.host" "bench/$src.c"
    "$OUT/$p.host" >"$OUT/$p.expect"
    echo "$p: $(wc -l <"$OUT/$p.hex") words, expect $(cat "$OUT/$p.expect")"
done
