#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Functional test of the RTL cell (stage 3, docs/cell-rtl.md): the AI layer
# runs on cell_mesh and must give the simulator's outputs with the
# simulator's number of link crossings.
#
# Cases: P TM TK BATCH SEED.
set -euo pipefail
cd "$(dirname "$0")/.."
CASES=${CASES:-"2 2 8 4 11
4 4 16 4 12
4 2 8 2 13
6 4 8 4 14
8 4 16 4 15"}
OUT=target/cell
mkdir -p "$OUT"
(cd sim && cargo build --offline --release --quiet)
fail=0
while read -r p tm tk b seed; do
    [ -n "$p" ] || continue
    dir="$OUT/layer-$p-$tm-$tk-$b"
    sim/target/release/lautan-sim rtl-layer "$dir" "$p" "$tm" "$tk" "$b" "$seed" >/dev/null
    iverilog -g2005 -Wall -Wno-sensitivity-entire-array -Wno-timescale -I "$dir" -o "$dir/tb.vvp" tb/tb_mesh.v rtl/cell/*.v
    res=$(cd "$dir" && vvp -n tb.vvp | grep -E 'RESULT|wrong|unexpected|timeout|crossings|MACs' || true)
    echo "p=$p tm=$tm tk=$tk batch=$b: $res"
    case "$res" in *"RESULT PASS"*) ;; *) fail=1 ;; esac
done <<<"$CASES"
exit $fail
