#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Energy of one hop between cells against one arithmetic operation (stage 1,
# docs/energi-lompatan.md).
#
# For each design: yosys maps it onto ASAP7 (RVT, typical corner; flip-flops
# on the smallest DFFHQNx1, not the x4 drive dfflibmap picks by itself), iverilog
# runs the gate-level netlist with random data at 1 GHz, and tools/liberty.py
# turns the toggles into energy per hop or per operation. The wire to the
# neighbouring cell is added afterwards from its length.
#
# The ASAP7 Liberty files are not in the repository. PDK_DIR (default
# ~/.local/share/pdk) must hold asap7/asap7sc7p5t_{AO,INVBUF,OA,SIMPLE,SEQ}_RVT_TT_*.lib
# (unzipped, from flow/platforms/asap7/lib of OpenROAD-flow-scripts).
set -euo pipefail
cd "$(dirname "$0")/.."
PDK_DIR=${PDK_DIR:-$HOME/.local/share/pdk}
CYCLES=${CYCLES:-2000}
OUT=target/energy
mkdir -p "$OUT"

LIBS=$(ls "$PDK_DIR"/asap7/asap7sc7p5t_*_RVT_TT_*.lib)
SEQ=$(ls "$PDK_DIR"/asap7/asap7sc7p5t_SEQ_RVT_TT_*.lib)
libargs=""
readlibs=""
for f in $LIBS; do
    libargs="$libargs -liberty $f"
    readlibs="$readlibs read_liberty -lib $f;"
done
[ -f "$OUT/asap7.cells.json" ] || python3 tools/liberty.py extract "$OUT/asap7.cells.json" $LIBS >/dev/null

# Wire to the neighbour: capacitance per um (assumed, a typical figure for
# intermediate metal layers, not from the ASAP7 technology files) and the
# lengths to report; 1000 um stands for an express lane.
WIRE_FF_PER_UM=${WIRE_FF_PER_UM:-0.2}
LENGTHS=${LENGTHS:-"50 100 200 1000"}

# design:testbench:operations per cycle:ports to report
DESIGNS="router5:router5:5:out_flat add32:op:1: mac8:op:1: mac32:op:1:"
: >"$OUT/results.txt"

for spec in $DESIGNS; do
    IFS=: read -r d tb ops port <<<"$spec"
    yosys -q -l "$OUT/$d.log" -p "
        read_verilog rtl/router5.v rtl/ops.v
        synth -flatten -top $d
        dfflibmap -liberty $SEQ -dont_use DFFHQx4_ASAP7_75t_R -dont_use DFFLQx4_ASAP7_75t_R
        abc $libargs -D 1000
        opt_clean -purge
        $readlibs
        write_json $OUT/$d.json
        write_verilog -noattr -norename $OUT/$d.net.v
    " >/dev/null
    python3 tools/liberty.py models "$OUT/asap7.cells.json" "$OUT/$d.json" "$OUT/$d.cells.v"
    # The same stimulus on the RTL and on the netlist must give the same
    # output checksum; otherwise the netlist or the cell models are wrong.
    iverilog -g2005 -o "$OUT/$d.rtl.vvp" -DNET="$d" -DVCD="\"$OUT/$d.rtl.vcd\"" -DCYCLES="$CYCLES" \
        "tb/tb_$tb.v" rtl/router5.v rtl/ops.v
    iverilog -g2005 -o "$OUT/$d.vvp" -DNET="$d" -DVCD="\"$OUT/$d.vcd\"" -DCYCLES="$CYCLES" \
        "tb/tb_$tb.v" "$OUT/$d.net.v" "$OUT/$d.cells.v"
    want=$(vvp -n "$OUT/$d.rtl.vvp" | grep checksum)
    got=$(vvp -n "$OUT/$d.vvp" | grep checksum)
    rm -f "$OUT/$d.rtl.vcd"
    if [ "$want" != "$got" ]; then
        echo "$d: netlist $got, RTL $want" >&2
        exit 1
    fi
    echo "$d $(python3 tools/liberty.py energy "$OUT/asap7.cells.json" "$OUT/$d.json" "$OUT/$d.vcd" \
        --cycles "$CYCLES" --ops "$ops" ${port:+--port $port})" >>"$OUT/results.txt"
done
cat "$OUT/results.txt"
python3 tools/liberty.py summary "$OUT/results.txt" "$WIRE_FF_PER_UM" $LENGTHS
