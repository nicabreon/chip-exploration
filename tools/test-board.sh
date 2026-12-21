#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Simulates the board design (rtl/board on rtl/cell) with iverilog for each
# mesh size in SIZES, as tools/fpga-board.sh will build it, and checks that
# RUNS runs pass (stage 4, docs/cell-board.md).
set -euo pipefail
cd "$(dirname "$0")/.."
SIZES=${SIZES:-"4 7"}
RUNS=${RUNS:-3}
# The image: P, then TM TK BATCH SEED of the AI layer (as tools/fpga-board.sh).
TM=${TM:-4}; TK=${TK:-16}; BATCH=${BATCH:-4}; SEED=${SEED:-21}
(cd sim && cargo build --offline --release --quiet)
fail=0
for p in $SIZES; do
    dir=target/board/sim-$p
    sim/target/release/lautan-sim rtl-layer "$dir" "$p" "$TM" "$TK" "$BATCH" "$SEED" >/dev/null
    iverilog -g2005 -Wall -Wno-sensitivity-entire-array -Wno-timescale -DRUNS="$RUNS" -I "$dir" \
        -o "$dir/tb.vvp" tb/tb_board.v rtl/board/board_*.v rtl/board/uart_tx.v rtl/cell/*.v
    out=$(cd "$dir" && vvp -n tb.vvp)
    echo "p=$p:"
    echo "$out" | tail -3
    case "$out" in *"BOARD PASS"*) ;; *) fail=1 ;; esac
done
exit $fail
