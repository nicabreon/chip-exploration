#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# System S2 (rtl/ref/kv_walker.v, docs/structured-memory.md step 9): the
# walker that owns its table must give the host's checksum for bench/kvmix.c
# with the heaviest mix (m2: about 40% PUT, 10% DELETE), through its
# registers and in one batch, without a cache and with a cache of 64 lines,
# and with the walker and its cache at half the core's clock (WDIV, behind
# tb/wk_bridge.v), and with a controller that refuses the walker while 4 requests
# are unfinished (MQ; tools/test-kv-wait.sh tests refusals on their own).
# Then faults are planted in copies of the RTL, each of which must give a
# wrong checksum or none (the cycle limit):
#   noclash   operations on one bucket may overlap a write (order lost)
#   fullmask  a one-word write writes the whole line (neighbours clobbered)
#   badfree   a deleted node is kept for reuse under the wrong number
#   nowt      the cache keeps a line unchanged when the walker writes it
# One protection never changes these checksums: a line on its way from DRAM is
# not kept when a write to it passes. tb/tb_walker_cache.v forces that order
# on the cache alone, with two more faults:
#   late      a write before the data arrive does not drop the line
#   now       nor does a write in the cycle they arrive
# All runs at once; about five minutes on an idle computer.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=target/kvtest
mkdir -p "$OUT"
MIXES=m2 VERS="kv kvb" bash tools/kv-build.sh >/dev/null
B=target/kv/bin
WANT=$(cat "$B/m2.want")

plant() {   # name, file, from, to
    sed "s/$3/$4/" "$2" >"$OUT/$1.v"
    if cmp -s "$2" "$OUT/$1.v"; then echo "fault $1 not planted"; exit 1; fi
}
plant noclash rtl/ref/kv_walker.v \
    '(s_wr || ctyp\[k\] != GET)) s_clash = 1'"'"'b1;' '(s_wr || ctyp[k] != GET)) s_clash = 1'"'"'b0;'
plant fullmask rtl/ref/kv_walker.v '16'"'"'d1 << addr\[5:2\], 6'"'"'d0' '16'"'"'hffff, 6'"'"'d0'
plant badfree rtl/ref/kv_walker.v 'fs\[fs_n\] <= r_nnum;' 'fs[fs_n] <= r_nnum + 32'"'"'d1;'
plant nowt rtl/ref/walker_cache.v 'if (here \&\& !(f_keep \&\& f_idx == idx))' 'if (1'"'"'b0)'

plant late rtl/ref/walker_cache.v 'if (pa\[s\]\[31:6\] == w_addr\[31:6\]) pkeep\[s\] <= 1'"'"'b0;' ';'
plant now rtl/ref/walker_cache.v ' \&\& !(wr \&\& w_addr\[31:6\] == pa\[dc\]\[31:6\])' ''

run() {   # name, program, cache lines, walker source, cache source, more options
    local lw
    lw=$(python3 -c "print(max(1, ($3 - 1).bit_length()))")
    iverilog -g2005 -Wno-timescale -o "$OUT/$1.vvp" -DKV -DPROG="\"$B/$2.m2.hex\"" \
        -DWCACHE=$3 -DWCIW=$lw -DMAXCYC=6000000 ${6:-} \
        tb/tb_rv32_dram.v tb/dram_model.v tb/mem_arb.v tb/wk_bridge.v \
        rtl/ref/rv32_core.v rtl/ref/dcache.v rtl/ref/sram_line.v "$4" "$5"
    vvp -n "$OUT/$1.vvp" | grep -E '^(all|region|wcache|TIMEOUT|dram_model|kv_walker|mem_arb|cross_fifo|mq)' >"$OUT/$1.txt" || true
    rm -f "$OUT/$1.vvp"
}
K=rtl/ref/kv_walker.v
WC=rtl/ref/walker_cache.v
run kv kv 0 $K $WC &
run kvb kvb 0 $K $WC &
run kvc kv 64 $K $WC &
run kvbc kvb 64 $K $WC &
run kvw kv 0 $K $WC -DWDIV=2 &
run kvbcw kvb 64 $K $WC -DWDIV=2 &
run kvq kv 0 $K $WC -DMQ=4 &
run kvbcwq kvb 64 $K $WC "-DWDIV=2 -DMQ=4" &
run noclash kv 0 "$OUT/noclash.v" $WC &
run fullmask kv 0 "$OUT/fullmask.v" $WC &
run badfree kvb 0 "$OUT/badfree.v" $WC &
run nowt kv 64 $K "$OUT/nowt.v" &
wait

fail=0
unit() { iverilog -g2005 -o "$OUT/unit.vvp" tb/tb_walker_cache.v "$1" && vvp -n "$OUT/unit.vvp"; }
if unit $WC | grep -q '^PASS'; then echo "cache alone: PASS"; else echo "cache alone: FAIL"; fail=1; fi
for n in late now; do
    if unit "$OUT/$n.v" | grep -q '^FAIL'; then echo "fault $n: caught (stale line kept)"
    else echo "fault $n: NOT CAUGHT"; fail=1; fi
done
for n in kv kvb kvc kvbc kvw kvbcw kvq kvbcwq; do
    if grep -q "^region .*checksum $WANT" "$OUT/$n.txt"; then
        echo "$n: PASS $(grep -hE '^(wcache|mq)' "$OUT/$n.txt" | tr '\n' ' ')"
    else
        echo "$n: FAIL want $WANT: $(head -c 200 "$OUT/$n.txt")"; fail=1
    fi
done
for n in noclash fullmask badfree nowt; do
    if grep -q "^region .*checksum $WANT" "$OUT/$n.txt"; then
        echo "fault $n: NOT CAUGHT"; fail=1
    else
        echo "fault $n: caught ($(grep -ohE 'checksum \w+|TIMEOUT|kv_walker: [a-z ]+' "$OUT/$n.txt" | head -1 || echo no result))"
    fi
done
[ $fail = 0 ] && echo "test-kv: PASS" || echo "test-kv: FAIL"
exit $fail
