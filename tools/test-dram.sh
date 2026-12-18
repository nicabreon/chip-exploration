#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Baseline system S0 (docs/memori-struktur.md): RV32I core + data cache +
# DRAM model (tb/tb_rv32_dram.v).
# 1. The stage-6 programs, whose data is all in on-chip SRAM, must give the
#    same checksum and the same cycle count as on the plain core
#    (tb/tb_rv32.v): the hold port and the cache add nothing when unused.
# 2. Each DRAM program must give the host's checksum; the region line is the
#    measurement.
# Env: T_HIT, T_MISS (cycles, default 60 and 100), DPROGS (default "chase").
set -euo pipefail
cd "$(dirname "$0")/.."
T_HIT=${T_HIT:-60}
T_MISS=${T_MISS:-100}
DPROGS=${DPROGS:-chase}
OUT=target/dram
mkdir -p "$OUT"
PROGS="sort hash parse $DPROGS" tools/build-bench.sh 2>&1 | grep -v 'RWX permissions' >/dev/null
B=target/bench
fail=0
run() {   # prog -> output lines
    iverilog -g2005 -Wno-timescale -o "$OUT/$1.vvp" -DPROG="\"$B/$1.hex\"" \
        -DT_HIT=$T_HIT -DT_MISS=$T_MISS \
        tb/tb_rv32_dram.v tb/dram_model.v rtl/ref/rv32_core.v rtl/ref/dcache.v rtl/ref/sram_line.v
    vvp -n "$OUT/$1.vvp" | grep -E '^(all|region|TIMEOUT)'
}
for p in sort hash parse; do
    iverilog -g2005 -Wno-timescale -o "$OUT/$p.plain.vvp" -DPROG="\"$B/$p.hex\"" \
        tb/tb_rv32.v rtl/ref/rv32_core.v
    plain=$(vvp -n "$OUT/$p.plain.vvp" | grep -oE 'cycles [0-9]+')
    got=$(run "$p" | grep '^all')
    want=$(cat "$B/$p.expect")
    if grep -q "checksum $want" <<<"$got" && grep -q "^all $plain " <<<"$got"; then
        echo "$p: PASS same as plain core ($plain)"
    else
        echo "$p: FAIL want $want and $plain, got: $got"
        fail=1
    fi
done
for p in $DPROGS; do
    got=$(run "$p")
    want=$(cat "$B/$p.expect")
    if grep -q "checksum $want" <<<"$got"; then
        echo "$p: PASS (T_HIT $T_HIT, T_MISS $T_MISS)"
    else
        echo "$p: FAIL want $want"
        fail=1
    fi
    echo "$got" | tee "$OUT/$p.$T_HIT.$T_MISS.txt"
done
exit $fail
