#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build the stage-6 B programs (bench/): for the RV32 reference core
# (RV32I, -O2, a 64 KiB image as 32-bit hex words for $readmemh) and for the
# host, whose printed checksum is the expected answer.
# Output: target/bench/NAME.hex, NAME.dis, NAME.expect.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=target/bench
mkdir -p "$OUT"
PROGS=${PROGS:-sort hash parse}
CC=${CC:-riscv64-unknown-elf-gcc}
CFLAGS="-march=rv32i -mabi=ilp32 -O2 -ffreestanding -fno-builtin -nostdlib -nostartfiles"
for p in $PROGS; do
    $CC $CFLAGS -T bench/link.ld -o "$OUT/$p.elf" bench/crt0.S "bench/$p.c" -lgcc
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
    gcc -O2 -DHOST -o "$OUT/$p.host" "bench/$p.c"
    "$OUT/$p.host" >"$OUT/$p.expect"
    echo "$p: $(wc -l <"$OUT/$p.hex") words, expect $(cat "$OUT/$p.expect")"
done
