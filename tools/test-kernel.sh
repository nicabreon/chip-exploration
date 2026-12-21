#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Simulates the stage 5 board design (rtl/board with KERNEL, on rtl/cell)
# with iverilog for each mesh size in SIZES: the kernel's script of
# `lautan-sim kernel-board`, run RUNS times, every run checked
# (docs/kernel.md).
set -euo pipefail
cd "$(dirname "$0")/.."
SIZES=${SIZES:-"8"}
RUNS=${RUNS:-2}
(cd sim && cargo build --offline --release --quiet)
fail=0
for p in $SIZES; do
    dir=target/kernel/sim-$p
    sim/target/release/lautan-sim kernel-board "$dir" "$p" | head -1
    iverilog -g2005 -Wall -Wno-sensitivity-entire-array -Wno-timescale -DKERNEL -DRUNS="$RUNS" \
        -I "$dir" -o "$dir/tb.vvp" tb/tb_board.v rtl/board/board_*.v rtl/board/uart_tx.v rtl/cell/*.v
    out=$(cd "$dir" && vvp -n tb.vvp)
    echo "p=$p:"
    echo "$out" | grep -E '^LK|BOARD' | tail -2
    case "$out" in *"BOARD PASS"*) ;; *) fail=1 ;; esac
done
exit $fail
