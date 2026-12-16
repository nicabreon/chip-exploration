#!/usr/bin/env bash
# Stage 4 on the Nexys Video (docs/papan.md), run from WSL with Vivado on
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
# 20 = 50 MHz up to 4x4, 25 = 40 MHz above, where 50 MHz fails timing or
# nearly does), TM TK BATCH SEED (the image, as tools/test-board.sh),
# VIVADO, PORT (default COM3), LINES (default 5).
set -euo pipefail
cd "$(dirname "$0")/.."
P=${P:-7}
if [ "$P" -le 4 ]; then CLK_DIV=${CLK_DIV:-20}; else CLK_DIV=${CLK_DIV:-25}; fi
TM=${TM:-4}; TK=${TK:-16}; BATCH=${BATCH:-4}; SEED=${SEED:-21}
VIVADO=${VIVADO:-/mnt/c/AMDDesignTools/2026.2/Vivado/bin/vivado.bat}
PORT=${PORT:-COM3}
LINES=${LINES:-5}
OUT=target/board/$P
WIN_TEMP=$(wslpath "$(cmd.exe /c 'echo %TEMP%' 2>/dev/null | tr -d '\r')")
WORK="$WIN_TEMP/lautan-sel-board-$P"

vivado() {
    (cd "$WORK" && cmd.exe /c "$(wslpath -w "$VIVADO")" -mode batch -nojournal -log "vivado-$1.log" \
        -source fpga-board.tcl -tclargs "$@" | tr -d '\r' | grep -E '^BOARD|ERROR|CRITICAL' || true)
}

case "${1:-}" in
build)
    (cd sim && cargo build --offline --release --quiet)
    mkdir -p "$OUT"
    sim/target/release/lautan-sim rtl-layer "$OUT/image" "$P" "$TM" "$TK" "$BATCH" "$SEED"
    rm -rf "$WORK"
    mkdir -p "$WORK/rtl" "$WORK/board"
    cp rtl/cell/*.v "$WORK/rtl/"
    cp rtl/board/*.v "$WORK/board/"
    cp "$OUT"/image/* fpga/nexys-video.xdc tools/fpga-board.tcl "$WORK/"
    vivado build out "$CLK_DIV"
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
