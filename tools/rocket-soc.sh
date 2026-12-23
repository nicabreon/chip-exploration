#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Bitstream of the Rocket (or NaxRiscv) + walker SoC for the Nexys Video
# (tools/soc_nexys_walker.py, docs/walker-board.md): LiteX generates it in WSL,
# Vivado builds it on the Windows side. Nothing is loaded into the board.
# 1. generate; 2. check that the devices Linux uses are where
# fpga/rocket/rocket.dts says; 3. Vivado, a progress line every 30 s (about
# 800 s in all); 4. only if timing is met: copy the bitstream and the board
# tools to the staging folder %TEMP%/litex-rocket.
# Env: LITEX (default ~/litex: a LiteX installation with venv/ and the changes
# in fpga/rocket/), SOC (default clean: output in $LITEX/rocket-SOC, staged
# as board-SOC.bit), CPU (rocket or naxriscv), CPU_ARGS (more options of
# LiteX), VIVADO, GEN_ONLY=1 (stop after step 2). NaxRiscv needs sbt in PATH.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO=$PWD
LITEX=${LITEX:-$HOME/litex}
SOC=${SOC:-clean}
CPU=${CPU:-rocket}
VIVADO=${VIVADO:-/mnt/c/AMDDesignTools/2026.2/Vivado/bin/vivado.bat}
R=$LITEX/rocket-$SOC
B=$R/build/digilent_nexys_video
TOP=digilent_nexys_video
step() { echo "[rocket-soc $(date +%H:%M:%S)] $*"; }

step "1/4 generate"
mkdir -p "$R"
DTS=fpga/rocket/$CPU.dts
case "$CPU ${CPU_ARGS:-}" in *"--cpu-count 2"*) DTS=fpga/rocket/nax2.dts ;; esac
case $CPU in
rocket) ARGS="--cpu-variant linuxnb --cpu-num-cores 1 --cpu-mem-width 2" ;;
# no L2, as Rocket: walk_clean.v only sees what leaves the last cache
naxriscv) ARGS="--xlen 64 --with-fpu --with-rvc --with-coherent-dma --l2-bytes 0 --update-repo no" ;;
esac
(
    . "$LITEX/venv/bin/activate"
    cd "$R"
    python "$REPO/tools/soc_nexys_walker.py" \
        --cpu-type "$CPU" $ARGS ${CPU_ARGS:-} \
        --sys-clk-freq 50e6 --with-sdcard --uart-baudrate 1000000 --uart-fifo-depth 2048 \
        --vivado-max-threads 8 --output-dir "$B" \
        --build --no-compile-gateware --csr-json "$B/csr.json" >gen.log 2>&1
) || { tail -25 "$R/gen.log"; exit 1; }

step "2/4 device addresses"
python3 -I - "$B/csr.json" "$DTS" <<'EOF'
import json, re, sys
csr = json.load(open(sys.argv[1]))
have = set(csr["csr_bases"].values()) | {r["addr"] for r in csr["csr_registers"].values()}
bad = 0
for name, addr in re.findall(r"(serial|mmc|soc_controller)@([0-9a-f]+) \{", open(sys.argv[2]).read()):
    ok = int(addr, 16) in have
    bad += not ok
    print("  %s 0x%s: %s" % (name, addr, "ok" if ok else "NOT IN THE SOC"))
sys.exit(bad != 0)
EOF
# a syntax error is found here in a second, not by Vivado
if command -v iverilog >/dev/null; then
    iverilog -g2012 -i -t null "$B/gateware/$TOP.v" >"$R/syntax.log" 2>&1 ||
        { grep -m5 -i error "$R/syntax.log"; step "THE GENERATED VERILOG IS WRONG"; exit 1; }
fi
[ -z "${GEN_ONLY:-}" ] || exit 0

step "3/4 Vivado"
GW=$B/gateware
WIN_TEMP=$(wslpath "$(cmd.exe /c 'echo %TEMP%' 2>/dev/null | tr -d '\r')")
WORK=$WIN_TEMP/litex-$TOP-$SOC     # made by this script only; one a SOC, so two can be built at once
STAGE=$WIN_TEMP/litex-rocket
rm -rf "$WORK"
mkdir -p "$WORK" "$STAGE" "$GW/out"
cp "$GW"/*.v "$GW"/*.xdc "$GW"/*.init "$GW/$TOP.tcl" "$WORK/"
# the sources the script reads by absolute path go beside it
grep -oE 'read_verilog \{/[^}]+\}' "$GW/$TOP.tcl" | sed -E 's/read_verilog \{(.*)\}/\1/' |
    while read -r f; do cp "$f" "$WORK/"; done
sed -i -E 's#read_verilog \{/[^}]*/([^/}]+)\}#read_verilog {\1}#' "$WORK/$TOP.tcl"
(cd "$WORK" && cmd.exe /c "$(wslpath -w "$VIVADO")" -mode batch -nojournal -log vivado.log -source $TOP.tcl) \
    >"$R/vivado-run.log" 2>&1 &
pid=$!
t0=$(date +%s)
while kill -0 $pid 2>/dev/null; do
    sleep 30
    phase=$(grep -E '^(Starting [A-Za-z_ ]+(Task|design)|Phase [0-9]+ [A-Z][A-Za-z ]+$|write_bitstream)' "$WORK/vivado.log" 2>/dev/null | tr -d '\r' | tail -1 || true)
    step "  $(($(date +%s) - t0)) s of about 800: ${phase:-starting}"
done
wait $pid || { grep -E '^ERROR' "$WORK/vivado.log" | head; exit 1; }
cp "$WORK/vivado.log" "$WORK/$TOP.bit" "$WORK"/*timing*.rpt "$WORK"/*utilization*.rpt "$GW/out/"
grep -A3 'WNS(ns)' "$GW/out/${TOP}_timing.rpt" | sed -n '1p;3p' | cut -c1-110
grep -E '^\| (Slice LUTs|Slice Registers|Block RAM Tile) ' "$GW/out/${TOP}_utilization_place.rpt" | sort -u | cut -c1-90
grep -hE '\| +(ExampleRocketSystem|NaxRiscvLitex_[0-9a-f]*|walker_litedram|u_batch|u_clean|u_walker|kv_litedram|u_kv) ' "$GW/out/${TOP}_utilization_hierarchical_place.rpt" | cut -c1-125
# a small memory of ours in block RAM may give a word's old value when it is
# read right after the write (walk_batch.v); walk_clean's bits are made for that
if grep -E 'Synth 8-6430.*(walk_batch|walker|u_batch|u_walker)' "$GW/out/vivado.log" | grep -v 'bits_reg'; then
    step "A BUFFER OF THE WALKER IS IN BLOCK RAM: not staged"
    exit 1
fi
grep -q 'All user specified timing constraints are met' "$GW/out/${TOP}_timing.rpt" ||
    { step "TIMING NOT MET: not staged"; exit 1; }

step "4/4 stage"
cp "$GW/out/$TOP.bit" "$STAGE/board-$SOC.bit"
cmp "$GW/out/$TOP.bit" "$STAGE/board-$SOC.bit"
cp tools/board-boot.py tools/board-send.py tools/board-boot.ps1 tools/jtag-load.py tools/jtag-load.tcl \
    tools/jtagbone.tcl tools/jtag-walker-test.tcl tools/fpga-board.tcl "$STAGE/"
step "done: $STAGE/board-$SOC.bit"
