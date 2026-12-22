#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# The walker's cache (rtl/ref/walker_cache.v) in system S1
# (tb/tb_rv32_dram.v): hashget with the walker, three rounds of GETs with
# every value changed in between (bench/hashget.c -DROUNDS=3), must give the
# host's checksum without a cache and with 32 and 256 lines. Then two faults
# are planted in a copy of the cache, and each must give a wrong checksum or
# none: lines kept across a handover (inv ignored), and a hit without a tag
# match (the walker then follows garbage and runs into the cycle limit,
# 6 million, 1.5 times a right run). All runs at once; about six minutes.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=target/wcache
mkdir -p "$OUT"
CC=${CC:-riscv64-unknown-elf-gcc}
CFLAGS="-march=rv32i -mabi=ilp32 -O2 -ffreestanding -fno-builtin -nostdlib -nostartfiles"
$CC $CFLAGS -DWALK -DROUNDS=3 -Wl,--no-warn-rwx-segments -T bench/link.ld \
    -o "$OUT/hw3.elf" bench/crt0.S bench/hashget.c -lgcc
riscv64-unknown-elf-objcopy -O binary "$OUT/hw3.elf" "$OUT/hw3.bin"
python3 - "$OUT/hw3.bin" "$OUT/hw3.hex" <<'EOF'
import struct, sys
b = open(sys.argv[1], "rb").read()
b += bytes(-len(b) % 4)
with open(sys.argv[2], "w") as f:
    for i in range(0, len(b), 4):
        f.write("%08x\n" % struct.unpack("<I", b[i:i + 4])[0])
EOF
gcc -O2 -DHOST -DWALK -DROUNDS=3 -o "$OUT/hw3.host" bench/hashget.c
WANT=$("$OUT/hw3.host")

# the planted faults, each in its own copy of the cache
sed 's/            if (inv) begin/            if (1'"'"'b0) begin/' rtl/ref/walker_cache.v >"$OUT/wc_noinv.v"
sed 's/wire          hit = w_req \&\& vld\[idx\] \&\& tg\[idx\] == tag;/wire          hit = w_req \&\& vld[idx];/' \
    rtl/ref/walker_cache.v >"$OUT/wc_notag.v"
for f in noinv notag; do
    if cmp -s rtl/ref/walker_cache.v "$OUT/wc_$f.v"; then echo "fault $f not planted"; exit 1; fi
done

run() {   # name, lines, log2(lines), cache source
    iverilog -g2005 -Wno-timescale -o "$OUT/$1.vvp" -DPROG="\"$OUT/hw3.hex\"" \
        -DWCACHE=$2 -DWCIW=$3 -DMAXCYC=6000000 \
        tb/tb_rv32_dram.v tb/dram_model.v tb/mem_arb.v \
        rtl/ref/rv32_core.v rtl/ref/dcache.v rtl/ref/sram_line.v rtl/ref/walker.v "$4"
    vvp -n "$OUT/$1.vvp" | grep -E '^(all|wcache|TIMEOUT|dram_model|walker)' >"$OUT/$1.txt" || true
    rm -f "$OUT/$1.vvp"
}
run none 0 1 rtl/ref/walker_cache.v &
run c32 32 5 rtl/ref/walker_cache.v &
run c256 256 8 rtl/ref/walker_cache.v &
run noinv 256 8 "$OUT/wc_noinv.v" &
run notag 32 5 "$OUT/wc_notag.v" &
wait

fail=0
for n in none c32 c256; do
    if grep -q "^all .*checksum $WANT" "$OUT/$n.txt"; then
        echo "$n: PASS $(grep -h wcache "$OUT/$n.txt" || true)"
    else
        echo "$n: FAIL want $WANT: $(head -c 200 "$OUT/$n.txt")"; fail=1
    fi
done
for n in noinv notag; do
    if grep -q "^all .*checksum $WANT" "$OUT/$n.txt"; then
        echo "fault $n: NOT CAUGHT"; fail=1
    else
        echo "fault $n: caught ($(grep -oE 'checksum \w+' "$OUT/$n.txt" | head -1 || echo no result))"
    fi
done
[ $fail = 0 ] && echo "test-walker-cache: PASS" || echo "test-walker-cache: FAIL"
exit $fail
