#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Stage 4 on the Nexys Video (docs/cell-board.md), run from WSL with Vivado on
# the Windows side.
#
#   tools/fpga-board.sh build    image of the AI layer on a P x P mesh, then
#                                bitstream (target/board/P/board.bit)
#   tools/fpga-board.sh program  load that bitstream into the FPGA (JTAG;
#                                configuration memory only, not the flash)
#   tools/fpga-board.sh read     print LINES status lines from the board's
#                                USB-UART (COM port PORT, 115200 baud)
#
# Env: P (mesh width, default 7), CLK_DIV (MMCM divider of 1000 MHz; default
# 20 = 50 MHz; with cell v0.1, 9x9 misses it by 0.28 ns, so use 22 = 45 MHz
# there), TM TK BATCH SEED (the image,
# as tools/test-board.sh), KERNEL=1 for stage 5 (the kernel's script of
# `lautan-sim kernel-board` instead of the AI layer; docs/kernel.md), VIVADO,
# PORT (default COM3), LINES (default 5).
set -euo pipefail
cd "$(dirname "$0")/.."
P=${P:-7}
CLK_DIV=${CLK_DIV:-20}
TM=${TM:-4}; TK=${TK:-16}; BATCH=${BATCH:-4}; SEED=${SEED:-21}
KERNEL=${KERNEL:-}
VIVADO=${VIVADO:-/mnt/c/AMDDesignTools/2026.2/Vivado/bin/vivado.bat}
PORT=${PORT:-COM3}
LINES=${LINES:-5}
NAME=$P${KERNEL:+-kernel}
OUT=target/board/$NAME
WIN_TEMP=$(wslpath "$(cmd.exe /c 'echo %TEMP%' 2>/dev/null | tr -d '\r')")
WORK="$WIN_TEMP/lautan-sel-board-$NAME"

vivado() {
    (cd "$WORK" && cmd.exe /c "$(wslpath -w "$VIVADO")" -mode batch -nojournal -log "vivado-$1.log" \
        -source fpga-board.tcl -tclargs "$@" | tr -d '\r' | grep -E '^BOARD|ERROR|CRITICAL' || true)
}

case "${1:-}" in
build)
    (cd sim && cargo build --offline --release --quiet)
    mkdir -p "$OUT"
    if [ -n "$KERNEL" ]; then
        sim/target/release/lautan-sim kernel-board "$OUT/image" "$P"
    else
        sim/target/release/lautan-sim rtl-layer "$OUT/image" "$P" "$TM" "$TK" "$BATCH" "$SEED"
    fi
    rm -rf "$WORK"
    mkdir -p "$WORK/rtl" "$WORK/board"
    cp rtl/cell/*.v "$WORK/rtl/"
    cp rtl/board/board_*.v rtl/board/uart_tx.v "$WORK/board/"
    cp "$OUT"/image/* fpga/nexys-video.xdc tools/fpga-board.tcl "$WORK/"
    vivado build out "$CLK_DIV" ${KERNEL:+KERNEL}
    cp "$WORK"/out/* "$WORK/vivado-build.log" "$OUT/"
    test -f "$OUT/board.bit"
    ;;
program)
    test -f "$OUT/board.bit"
    mkdir -p "$WORK"
    cp tools/fpga-board.tcl "$WORK/"
    cp "$OUT/board.bit" "$WORK/board.bit"
    vivado program board.bit
    ;;
read)
    powershell.exe -NoProfile -Command "
        \$p = New-Object System.IO.Ports.SerialPort '$PORT', 115200, 'None', 8, 'One'
        \$p.ReadTimeout = 5000
        \$p.Open()
        try {
            \$null = \$p.ReadLine()  # the first line may start mid-way
            for (\$i = 0; \$i -lt $LINES; \$i++) { \$p.ReadLine().TrimEnd() }
        } finally { \$p.Close() }
    " | tr -d '\r'
    ;;
*)
    sed -n '2,15p' "$0"
    exit 2
    ;;
esac
