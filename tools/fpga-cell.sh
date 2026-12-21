#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Synthesis of the RTL cell for the Nexys Video's Artix-7 with Vivado on the
# Windows side (stage 3, docs/cell-rtl.md). Runs from WSL: copies rtl/cell to
# a Windows temporary folder, runs tools/fpga-cell.tcl in batch mode, and
# copies the reports to target/fpga.
#
# Env: VIVADO (vivado.bat, as a WSL path), PERIOD (ns, default 10), MESH
# (mesh width to synthesise for utilization, 0 for none; default 4).
set -euo pipefail
cd "$(dirname "$0")/.."
VIVADO=${VIVADO:-/mnt/c/AMDDesignTools/2026.2/Vivado/bin/vivado.bat}
PERIOD=${PERIOD:-10}
MESH=${MESH:-4}
WIN_TEMP=$(wslpath "$(cmd.exe /c 'echo %TEMP%' 2>/dev/null | tr -d '\r')")
WORK="$WIN_TEMP/lautan-sel-fpga"
rm -rf "$WORK"
mkdir -p "$WORK/rtl"
cp rtl/cell/*.v "$WORK/rtl/"
cp tools/fpga-cell.tcl "$WORK/"
(cd "$WORK" && cmd.exe /c "$(wslpath -w "$VIVADO")" -mode batch -nojournal -log vivado.log \
    -source fpga-cell.tcl -tclargs rtl out "$PERIOD" "$MESH" | tr -d '\r' | grep -E '^CELL|ERROR|CRITICAL' || true)
mkdir -p target/fpga
cp "$WORK"/out/* "$WORK/vivado.log" target/fpga/
cat target/fpga/cell.summary.txt
