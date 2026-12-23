#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Size and highest clock of the board's S2 (rtl/board/kv_litedram.v) on the Nexys
# Video's Artix-7 (xc7a200tsbg484-1) for several numbers of operations at once:
# Vivado, out of context, register-to-register paths only. In a whole system there
# is less room, so the clock is lower. Run from WSL with Vivado on the Windows
# side, as tools/fpga-fmax.sh. Nothing is loaded into the board.
#
# Usage: fpga-kv.sh [OPERATIONS/LINES OF THE LIST IN FLIGHT ...] (8/4 16/8 32/8)
# Env: PERIOD (target clock period in ns, default 12), VIVADO.
# Reports in target/fpga-kv/. A few minutes for each.
set -euo pipefail
cd "$(dirname "$0")/.."
PERIOD=${PERIOD:-12}
VIVADO=${VIVADO:-/mnt/c/AMDDesignTools/2026.2/Vivado/bin/vivado.bat}
[ $# -gt 0 ] || set -- 8/4 16/8 32/8
OUT=target/fpga-kv
WIN_TEMP=$(wslpath "$(cmd.exe /c 'echo %TEMP%' 2>/dev/null | tr -d '\r')")
WORK="$WIN_TEMP/lautan-sel-kv"
rm -rf "$WORK"
mkdir -p "$WORK/rtl" "$OUT"
cp rtl/ref/kv_walker.v rtl/board/kv_litedram.v "$WORK/rtl/"
cp tools/fpga-kv.tcl "$WORK/"
(cd "$WORK" && cmd.exe /c "$(wslpath -w "$VIVADO")" -mode batch -nojournal -log vivado.log \
    -source fpga-kv.tcl -tclargs "$PERIOD" out "$@" | tr -d '\r' | grep --line-buffered -E '^KV|^ERROR|CRITICAL' || true)
cp "$WORK"/out/* "$WORK/vivado.log" "$OUT/"
echo "operations/lines   LUT  LUTRAM     FF  BRAM36  highest clock"
for x in "$@"; do
    s=$(tr -d '\r' <"$OUT/vivado.log" | awk -v c="${x%/*}" -v l="${x#*/}" '$1 == "KV" && $2 == c && $3 == l {print $5}')
    [ -n "$s" ] || { echo "fpga-kv: $x failed, see $OUT/vivado.log" >&2; exit 1; }
    tr -d '\r' <"$OUT/util-${x%/*}-${x#*/}.txt" | awk -F'|' -v x="$x" -v p="$PERIOD" -v s="$s" '$2 ~ /^ kv_litedram / {
        printf "%-16s %5d  %6d  %5d  %6.1f  %4.0f MHz\n", x, $4, $6, $8, $9 + $10 / 2, 1000 / (p - s); exit}'
done
