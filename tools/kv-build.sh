#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build bench/kvmix.c (docs/structured-memory.md, step 9) for the RV32 core
# in every version and mix, into target/kv/bin: NAME.MIX.hex, and the host's
# checksum of each mix in MIX.want. Each version is also run on the host,
# whose checksum must equal the plain one (the versions keep every bucket's
# operations in order, so they build the same table).
# Mixes (DELETEs and PUTs of every 128): m0 0/0 (GETs only), m1 3/10 (about
# 2% DELETE, 8% PUT), m2 13/51 (about 10% DELETE, 40% PUT).
# Versions: plain, pf4 (prefetch 4 ahead), amac8 / amac16 (AMAC with 8 / 16
# slots), walk (S1, writes by the core with handover), kv (S2, registers),
# kvb (S2, one batch).
set -euo pipefail
cd "$(dirname "$0")/.."
B=target/kv/bin
mkdir -p "$B"
CC=${CC:-riscv64-unknown-elf-gcc}
CFLAGS="-march=rv32i -mabi=ilp32 -O2 -ffreestanding -fno-builtin -nostdlib -nostartfiles"
declare -A MIXF=([m0]="-DDELN=0u -DPUTN=0u" [m1]="-DDELN=3u -DPUTN=10u" [m2]="-DDELN=13u -DPUTN=51u")
declare -A VERF=([plain]="" [pf4]="-DPREFETCH -DDIST=4u" [amac8]="-DPREFETCH -DAMAC -DG=8u"
                 [amac16]="-DPREFETCH -DAMAC -DG=16u" [walk]="-DWALK" [kv]="-DKV" [kvb]="-DKV -DBATCH")
MIXES=${MIXES:-m0 m1 m2}
VERS=${VERS:-plain pf4 amac8 amac16 walk kv kvb}
bad=0
for m in $MIXES; do
    gcc -O2 -DHOST ${MIXF[$m]} -o "$B/host.$m" bench/kvmix.c
    "$B/host.$m" >"$B/$m.want"
    for v in $VERS; do
        f="${MIXF[$m]} ${VERF[$v]}"
        gcc -O2 -DHOST $f -o "$B/$v.$m.host" bench/kvmix.c
        if [ "$("$B/$v.$m.host")" != "$(cat "$B/$m.want")" ]; then
            echo "$v.$m: host checksum $("$B/$v.$m.host"), plain $(cat "$B/$m.want")"; bad=1
        fi
        $CC $CFLAGS $f -Wl,--no-warn-rwx-segments -T bench/link.ld -o "$B/$v.$m.elf" bench/crt0.S bench/kvmix.c -lgcc
        riscv64-unknown-elf-objcopy -O binary "$B/$v.$m.elf" "$B/$v.$m.bin"
        python3 - "$B/$v.$m.bin" "$B/$v.$m.hex" <<'EOF'
import struct, sys
b = open(sys.argv[1], "rb").read()
b += bytes(-len(b) % 4)
with open(sys.argv[2], "w") as f:
    for i in range(0, len(b), 4):
        f.write("%08x\n" % struct.unpack("<I", b[i:i + 4])[0])
EOF
    done
    echo "$m: want $(cat "$B/$m.want")"
done
exit $bad
