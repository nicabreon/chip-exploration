#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# System S2 (rtl/ref/kv_walker.v) against a DRAM controller that refuses
# requests at random (tb/tb_kv_wait.v): every result right, a refused request
# held unchanged, and no batch result counted before it is in memory; without a
# cache and with one, on the core's clock and on a slower one, with few
# buckets (operations wait for each other) and many (they overlap).
# Then faults are planted in copies of the RTL, and each must be noticed:
#   wdrop    the walker goes on when it is refused (the request is lost)
#   cdrop    its cache does
#   bdrop    the queue between the clocks does
#   bfull    that queue takes requests when it is full
#   early    a batch result counts once it has left the walker, not when the
#            controller has it (what the walker did before it could be refused)
#   late, now, nowt, noclash   as in tools/test-kv.sh (now is rare: 12 rounds
#            catch it with one seed in two, so it has 100 and 16 buckets)
# All at once, JOBS (default nproc - 2) in parallel; under a minute.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=target/kvwait
mkdir -p "$OUT"
rm -f "$OUT"/*.txt
JOBS=${JOBS:-$(( $(nproc) > 3 ? $(nproc) - 2 : 1 ))}
K=rtl/ref/kv_walker.v
W=rtl/ref/walker_cache.v
R=tb/wk_bridge.v

plant() {   # name, file, from, to
    sed "s/$3/$4/" "$2" >"$OUT/$1.v"
    if cmp -s "$2" "$OUT/$1.v"; then echo "fault $1 not planted"; exit 1; fi
}
plant wdrop $K 'if (d_req \&\& !d_ready) begin' 'if (1'"'"'b0) begin'
plant early $K 'else if (d_posted) done' 'else if (d_req \&\& d_ready \&\& d_we \&\& d_nc) done'
plant noclash $K '(s_wr || ctyp\[k\] != GET)) s_clash = 1'"'"'b1;' '(s_wr || ctyp[k] != GET)) s_clash = 1'"'"'b0;'
plant cdrop $W 'w_ready = !d_req || d_ready;' 'w_ready = 1'"'"'b1;'
plant nowt $W 'if (here \&\& !(f_keep \&\& f_idx == idx))' 'if (1'"'"'b0)'
plant late $W 'if (pa\[s\]\[31:6\] == w_addr\[31:6\]) pkeep\[s\] <= 1'"'"'b0;' ';'
plant now $W ' \&\& !(wr \&\& w_addr\[31:6\] == pa\[dc\]\[31:6\])' ''
plant bdrop $R '\.pop(m_ready)' '.pop(1'"'"'b1)'
plant bfull $R 'assign ready = held < (1 << AW);' 'assign ready = 1'"'"'b1;'

C4="-DLINES=4 -DLIW=2"
C64="-DLINES=64 -DLIW=6"
X16="-DCTX=16 -DCTXW=4"
MANY="-DBUCKETS=64"
job="$OUT/jobs.lst"
cat >"$job" <<EOF
ok plain - $K $W $R
ok many - $K $W $R $MANY $X16
ok many-hard - $K $W $R $MANY $X16 -DHARD
ok c4 - $K $W $R $C4
ok c64-many - $K $W $R $C64 $MANY
ok c4-hard - $K $W $R $C4 $MANY -DHARD
ok half - $K $W $R -DWDIV=2 $MANY
ok half-c4-hard - $K $W $R -DWDIV=2 $C4 $X16 $MANY -DHARD
ok eighth-c64 - $K $W $R -DWDIV=8 $C64 $MANY
fault wdrop - $OUT/wdrop.v $W $R $MANY
fault early - $OUT/early.v $W $R $C4 -DHARD
fault early-w - $OUT/early.v $W $R -DWDIV=2 -DHARD
fault noclash - $OUT/noclash.v $W $R
fault cdrop - $K $OUT/cdrop.v $R $C4 $MANY
fault nowt - $K $OUT/nowt.v $R $C4
fault late - $K $OUT/late.v $R $C64 $MANY
fault now - $K $OUT/now.v $R $C64 -DBUCKETS=16 -DROUNDS=100
fault bdrop - $K $W $OUT/bdrop.v -DWDIV=2 $MANY
fault bfull - $K $W $OUT/bfull.v -DWDIV=2 $MANY $X16 -DHARD
EOF
one() {   # kind, name, -, three sources, options
    local kind=$1 n=$2 src="$4 $5 $6"; shift 6
    case "$*" in *ROUNDS*) ;; *) set -- "$@" -DROUNDS=${ROUNDS:-12} ;; esac
    iverilog -g2005 -o "$OUT/$n.vvp" "$@" ${SEED:+-DSEED=$SEED} \
        tb/tb_kv_wait.v $src >"$OUT/$n.txt" 2>&1 && vvp -n "$OUT/$n.vvp" >>"$OUT/$n.txt" 2>&1 || true
    rm -f "$OUT/$n.vvp"
}
export -f one
export OUT
xargs -P "$JOBS" -L 1 bash -c 'one "$@"' _ <"$job"

fail=0
while read -r kind n _; do
    r=FAIL
    if grep -q '^PASS' "$OUT/$n.txt"; then r=PASS; fi
    if [ $kind = ok ]; then
        echo "$n: $r  $(grep -h '^requests' "$OUT/$n.txt" || head -c 300 "$OUT/$n.txt")"
        [ $r = PASS ] || fail=1
    elif [ $r = PASS ] || grep -q 'error' "$OUT/$n.txt"; then
        echo "fault $n: NOT CAUGHT"; fail=1
    else
        echo "fault $n: caught ($(head -1 "$OUT/$n.txt"))"
    fi
done <"$job"
[ $fail = 0 ] && echo "test-kv-wait: PASS" || echo "test-kv-wait: FAIL"
exit $fail
