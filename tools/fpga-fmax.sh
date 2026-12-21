#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Highest clock of the memory systems (core + data cache + walker + on-chip
# SRAM, rtl/board/mem_sys_fmax.v) on the Nexys Video's Artix-7
# (xc7a200tsbg484-1): Vivado, out of context, register-to-register paths
# only, no DRAM controller. Run from WSL with Vivado on the Windows side, as
# tools/fpga-board.sh. Nothing is loaded into the board.
#
# Env: PERIOD (target clock period in ns, default 8), VIVADO.
# Prints the worst setup slack, of the whole and of the paths inside each
# block and between blocks; the highest clock is then about
# 1000 / (PERIOD - slack) MHz. Reports in target/fpga-fmax/.
set -euo pipefail
cd "$(dirname "$0")/.."
PERIOD=${PERIOD:-8}
VIVADO=${VIVADO:-/mnt/c/AMDDesignTools/2026.2/Vivado/bin/vivado.bat}
OUT=target/fpga-fmax
WIN_TEMP=$(wslpath "$(cmd.exe /c 'echo %TEMP%' 2>/dev/null | tr -d '\r')")
WORK="$WIN_TEMP/lautan-sel-fmax"
rm -rf "$WORK"
mkdir -p "$WORK/rtl" "$OUT"
cp rtl/ref/rv32_core.v rtl/ref/dcache.v rtl/ref/sram_line.v rtl/ref/walker.v \
    rtl/board/mem_sys_fmax.v "$WORK/rtl/"
cp tools/fpga-fmax.tcl "$WORK/"
(cd "$WORK" && cmd.exe /c "$(wslpath -w "$VIVADO")" -mode batch -nojournal -log vivado.log \
    -source fpga-fmax.tcl -tclargs "$PERIOD" out | tr -d '\r' | grep -E '^FMAX|ERROR|CRITICAL' || true)
cp "$WORK"/out/* "$WORK/vivado.log" "$OUT/"
wns=$(awk '/^FMAX period/ {print $5}' "$OUT/vivado.log" | tail -1)
python3 -c "p, s = $PERIOD, float('$wns'); print(f'period {p} ns, worst slack {s:.3f} ns, highest clock about {1000 / (p - s):.0f} MHz')"
awk -v p="$PERIOD" '/^FMAX block/ {printf "  %-18s slack %7.3f ns, %2d logic levels, about %3.0f MHz\n", $3, $5, $7, 1000 / (p - $5)}' "$OUT/vivado.log"
