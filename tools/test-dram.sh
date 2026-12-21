#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Systems S0, S0+ and S1 (docs/structured-memory.md): RV32I core + data cache
# + DRAM model, with the walker beside the DRAM controller
# (tb/tb_rv32_dram.v). They are the same hardware: S0+ runs the -pf and
# -amac builds of the programs (prefetch hints; AMAC interleaving), S1 the
# -walk builds (walks handed to the walker).
# 1. The stage-6 programs, whose data is all in on-chip SRAM, must give the
#    same checksum and the same cycle count as on the plain core
#    (tb/tb_rv32.v): cache, clock gate and walker add nothing when unused.
# 2. Each DRAM program must give the host's checksum; its "region" line is
#    the measurement, kept in target/dram/NAME.THIT.TMISS.MSHRS.WCTX.TNEAR.txt.
# Env: T_HIT, T_MISS (cycles, default 60 and 100), MSHRS (default 8),
# WCTX (walker contexts, default 8), T_NEAR (cycles the walker's DRAM
# accesses save by sitting at the controller, default 0), DPROGS (default
# "chase chaselin chaselin-pf embed embed-pf embed-amac hashget hashget-pf
# hashget-amac hashget-walk"; run in parallel).
set -euo pipefail
cd "$(dirname "$0")/.."
T_HIT=${T_HIT:-60}
T_MISS=${T_MISS:-100}
MSHRS=${MSHRS:-8}
WCTX=${WCTX:-8}
T_NEAR=${T_NEAR:-0}
lg() { case $1 in 1) echo 1 ;; 2) echo 1 ;; 4) echo 2 ;; 8) echo 3 ;; 16) echo 4 ;; *) echo "$2: 1 2 4 8 16" >&2; exit 2 ;; esac; }
MW=$(lg "$MSHRS" MSHRS)
WCW=$(lg "$WCTX" WCTX)
DPROGS=${DPROGS:-chase chaselin chaselin-pf embed embed-pf embed-amac hashget hashget-pf hashget-amac hashget-walk}
OUT=target/dram
mkdir -p "$OUT"
PROGS="sort hash parse $DPROGS" tools/build-bench.sh 2>&1 | grep -v 'RWX permissions' >/dev/null
B=target/bench
TAG="$T_HIT.$T_MISS.$MSHRS.$WCTX.$T_NEAR"
fail=0
run() {   # prog -> output lines
    local v="$OUT/$1.$TAG.vvp"
    iverilog -g2005 -Wno-timescale -o "$v" -DPROG="\"$B/$1.hex\"" \
        -DT_HIT=$T_HIT -DT_MISS=$T_MISS -DMSHRS=$MSHRS -DMW=$MW \
        -DWCTX=$WCTX -DWCW=$WCW -DT_NEAR=$T_NEAR \
        tb/tb_rv32_dram.v tb/dram_model.v tb/mem_arb.v \
        rtl/ref/rv32_core.v rtl/ref/dcache.v rtl/ref/sram_line.v rtl/ref/walker.v
    vvp -n "$v" | grep -E '^(all|phase|region|TIMEOUT|dcache|dram_model|mem_arb|walker)'
}
# every simulation at once, each with its own output file
for p in $DPROGS; do
    run "$p" >"$OUT/$p.$TAG.txt" &
done
plain() {   # prog -> its line on the plain core
    local p=$1
    iverilog -g2005 -Wno-timescale -o "$OUT/$p.plain.vvp" -DPROG="\"$B/$p.hex\"" \
        tb/tb_rv32.v rtl/ref/rv32_core.v
    vvp -n "$OUT/$p.plain.vvp" | grep -oE 'cycles [0-9]+'
}
for p in sort hash parse; do
    plain "$p" >"$OUT/$p.plain.txt" &
    run "$p" >"$OUT/$p.$TAG.txt" &
done
wait
for p in sort hash parse; do
    plain=$(cat "$OUT/$p.plain.txt")
    got=$(grep '^all' "$OUT/$p.$TAG.txt" || true)
    want=$(cat "$B/$p.expect")
    if grep -q "checksum $want" <<<"$got" && [ -n "$plain" ] && grep -q "^all $plain " <<<"$got"; then
        echo "$p: PASS same as plain core ($plain)"
    else
        echo "$p: FAIL want $want and $plain, got: $got"
        fail=1
    fi
done
for p in $DPROGS; do
    f="$OUT/$p.$TAG.txt"
    want=$(cat "$B/$p.expect")
    if grep -q "^region .*checksum $want" "$f"; then
        echo "$p: PASS (T_HIT $T_HIT, T_MISS $T_MISS, MSHRS $MSHRS, WCTX $WCTX, T_NEAR $T_NEAR)"
    else
        echo "$p: FAIL want $want"
        fail=1
    fi
    cat "$f"
done
exit $fail
