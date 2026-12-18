#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Systems S0 and S0+ (docs/memori-struktur.md): RV32I core + data cache +
# DRAM model (tb/tb_rv32_dram.v). S0+ is the same hardware running the -pf
# and -amac builds of the programs (prefetch hints; AMAC interleaving).
# 1. The stage-6 programs, whose data is all in on-chip SRAM, must give the
#    same checksum and the same cycle count as on the plain core
#    (tb/tb_rv32.v): the cache and the clock gate add nothing when unused.
# 2. Each DRAM program must give the host's checksum; its "region" line is
#    the measurement, kept in target/dram/NAME.THIT.TMISS.MSHRS.txt.
# Env: T_HIT, T_MISS (cycles, default 60 and 100), MSHRS (default 8),
# DPROGS (default "chase chaselin chaselin-pf embed embed-pf embed-amac
# hashget hashget-pf hashget-amac";
# run in parallel).
set -euo pipefail
cd "$(dirname "$0")/.."
T_HIT=${T_HIT:-60}
T_MISS=${T_MISS:-100}
MSHRS=${MSHRS:-8}
case $MSHRS in 1) MW=1 ;; 2) MW=1 ;; 4) MW=2 ;; 8) MW=3 ;; 16) MW=4 ;; *) echo "MSHRS: 1 2 4 8 16"; exit 2 ;; esac
DPROGS=${DPROGS:-chase chaselin chaselin-pf embed embed-pf embed-amac hashget hashget-pf hashget-amac}
OUT=target/dram
mkdir -p "$OUT"
PROGS="sort hash parse $DPROGS" tools/build-bench.sh 2>&1 | grep -v 'RWX permissions' >/dev/null
B=target/bench
fail=0
run() {   # prog -> output lines
    local v="$OUT/$1.$T_HIT.$T_MISS.$MSHRS.vvp"
    iverilog -g2005 -Wno-timescale -o "$v" -DPROG="\"$B/$1.hex\"" \
        -DT_HIT=$T_HIT -DT_MISS=$T_MISS -DMSHRS=$MSHRS -DMW=$MW \
        tb/tb_rv32_dram.v tb/dram_model.v rtl/ref/rv32_core.v rtl/ref/dcache.v rtl/ref/sram_line.v
    vvp -n "$v" | grep -E '^(all|phase|region|TIMEOUT|dcache|dram_model)'
}
for p in sort hash parse; do
    iverilog -g2005 -Wno-timescale -o "$OUT/$p.plain.vvp" -DPROG="\"$B/$p.hex\"" \
        tb/tb_rv32.v rtl/ref/rv32_core.v
    plain=$(vvp -n "$OUT/$p.plain.vvp" | grep -oE 'cycles [0-9]+')
    got=$(run "$p" | grep '^all' || true)
    want=$(cat "$B/$p.expect")
    if grep -q "checksum $want" <<<"$got" && grep -q "^all $plain " <<<"$got"; then
        echo "$p: PASS same as plain core ($plain)"
    else
        echo "$p: FAIL want $want and $plain, got: $got"
        fail=1
    fi
done
for p in $DPROGS; do
    run "$p" >"$OUT/$p.$T_HIT.$T_MISS.$MSHRS.txt" &
done
wait
for p in $DPROGS; do
    f="$OUT/$p.$T_HIT.$T_MISS.$MSHRS.txt"
    want=$(cat "$B/$p.expect")
    if grep -q "^region .*checksum $want" "$f"; then
        echo "$p: PASS (T_HIT $T_HIT, T_MISS $T_MISS, MSHRS $MSHRS)"
    else
        echo "$p: FAIL want $want"
        fail=1
    fi
    cat "$f"
done
exit $fail
