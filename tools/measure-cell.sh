#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Energy of the RTL cell's router and task engine on ASAP7 (stage 3,
# docs/cell-rtl.md), in three clocking variants:
#   plain  no clock gating
#   gated  yosys `clockgate` puts every group of at least MIN_CG flip-flops
#          that share an enable behind one ICGx1 clock gate
#   sleep  as gated, and the block's own gate (rtl/cell/cell_cg.v) becomes an
#          ICGx1 too, so an idle block takes no clock
#
# Same method as tools/measure-energy.sh: yosys maps the design onto ASAP7
# (RVT, typical corner, flip-flops on DFFHQNx1), iverilog runs the netlist,
# tools/liberty.py turns the toggles into energy. The netlist must give the
# RTL's checksum in every mode. The SRAM is not synthesised: the engine's
# reads are charged with the CACTI figure of docs/sram-energy.md.
set -euo pipefail
cd "$(dirname "$0")/.."
PDK_DIR=${PDK_DIR:-$HOME/.local/share/pdk}
CYCLES=${CYCLES:-2000}
TOKENS=${TOKENS:-48}
MIN_CG=${MIN_CG:-4}
# MAC lanes of the engines measured (stage 6: vector engine), and the
# clocking variants and blocks; e.g. LANES="1 4 8 16" GATINGS=sleep BLOCKS=engine.
LANES=${LANES:-1}
GATINGS=${GATINGS:-plain gated sleep}
BLOCKS=${BLOCKS:-router engine}
# 128-bit read of 16 KiB at 22 nm (CACTI, measured) times the 7 nm scale
# (assumed), as in sim/src/energy.rs.
SRAM_READ_FJ=${SRAM_READ_FJ:-$(python3 -c 'print(round(1542.36 * 0.35, 1))')}
OUT=target/cell-energy
mkdir -p "$OUT"

LIBS=$(ls "$PDK_DIR"/asap7/asap7sc7p5t_*_RVT_TT_*.lib)
SEQ=$(ls "$PDK_DIR"/asap7/asap7sc7p5t_SEQ_RVT_TT_*.lib)
libargs=""
readlibs=""
for f in $LIBS; do
    libargs="$libargs -liberty $f"
    readlibs="$readlibs read_liberty -lib $f;"
done
python3 tools/liberty.py extract "$OUT/asap7.cells.json" $LIBS >/dev/null

# The block clock gate of rtl/cell/cell_cg.v, as a wire or as an ICGx1.
cat >"$OUT/cg-wire.v" <<'V'
module cell_cg (input wire clk, input wire en, output wire gclk);
    assign gclk = clk;
endmodule
V
cat >"$OUT/cg-icg.v" <<'V'
module cell_cg (input wire clk, input wire en, output wire gclk);
    ICGx1_ASAP7_75t_R g (.CLK(clk), .ENA(en), .SE(1'b0), .GCLK(gclk));
endmodule
V

# synth NAME TOP FILE GATING PRE
synth() {
    local name=$1 top=$2 file=$3 gating=$4 pre=$5 cg="" stub=$OUT/cg-wire.v
    if [ "$gating" != plain ]; then
        cg="clockgate -pos ICGx1_ASAP7_75t_R ENA:CLK:GCLK -tie_lo SE -min_net_size $MIN_CG"
    fi
    if [ "$gating" = sleep ]; then
        stub=$OUT/cg-icg.v
    fi
    yosys -q -l "$OUT/$name.log" -p "
        $readlibs
        read_verilog $file $stub
        $pre
        synth -flatten -top $top
        $cg
        dfflibmap -liberty $SEQ -dont_use DFFHQx4_ASAP7_75t_R -dont_use DFFLQx4_ASAP7_75t_R
        abc $libargs -D 1000
        opt_clean -purge
        tee -o $OUT/$name.stat stat -liberty $SEQ
        write_json $OUT/$name.json
        write_verilog -noattr -norename $OUT/$name.net.v
    " >/dev/null
    python3 tools/liberty.py models "$OUT/asap7.cells.json" "$OUT/$name.json" "$OUT/$name.cells.v"
}

# run NAME TB RTL DEFINES...: RTL and netlist, same stimulus; prints the
# netlist's report line.
run() {
    local name=$1 tb=$2 rtl=$3 tag=$4
    shift 4
    iverilog -g2005 -Wno-timescale -o "$OUT/$name.$tag.rtl.vvp" -DVCD="\"$OUT/$name.$tag.rtl.vcd\"" "$@" "$tb" "$rtl" rtl/cell/cell_cg.v
    iverilog -g2005 -Wno-timescale -o "$OUT/$name.$tag.vvp" -DGATE -DVCD="\"$OUT/$name.$tag.vcd\"" "$@" \
        "$tb" "$OUT/$name.net.v" "$OUT/$name.cells.v"
    local want got
    want=$(vvp -n "$OUT/$name.$tag.rtl.vvp" | grep checksum)
    got=$(vvp -n "$OUT/$name.$tag.vvp" | grep checksum)
    rm -f "$OUT/$name.$tag.rtl.vcd"
    if [ "$want" != "$got" ]; then
        echo "$name $tag: netlist '$got', RTL '$want'" >&2
        exit 1
    fi
    echo "$got"
}

RES="$OUT/results.txt"
: >"$RES"
for gating in $GATINGS; do
  if [[ " $BLOCKS " == *" router "* ]]; then
    name=router-$gating
    synth "$name" cell_router rtl/cell/cell_router.v "$gating" "chparam -set MY_X 1 -set MY_Y 1 cell_router"
    m=0
    for mode in through full idle quarter; do
        line=$(run "$name" tb/tb_cell_router.v rtl/cell/cell_router.v "$mode" -DMODE=$m -DCYCLES="$CYCLES")
        flits=$(sed -E 's/.*flits ([0-9]+).*/\1/' <<<"$line")
        e=$(python3 tools/liberty.py energy "$OUT/asap7.cells.json" "$OUT/$name.json" "$OUT/$name.$mode.vcd" \
            --cycles "$CYCLES" --ops 1)
        echo "router $gating $mode $CYCLES $flits 0 0 $e" >>"$RES"
        m=$((m + 1))
    done
  fi

  if [[ " $BLOCKS " == *" engine "* ]]; then
    for l in $LANES; do
        blk=engine; name=engine-$gating
        if [ "$l" != 1 ]; then blk=engineL$l; name=engine-L$l-$gating; fi
        synth "$name" cell_engine rtl/cell/cell_engine.v "$gating" "chparam -set L $l cell_engine"
        line=$(run "$name" tb/tb_cell_engine.v rtl/cell/cell_engine.v macv -DMODE=0 -DTOKENS="$TOKENS" -DIDLE=0 -DLANES="$l")
        read -r cyc macs reads <<<"$(sed -E 's/cycles ([0-9]+) macs ([0-9]+) reads ([0-9]+).*/\1 \2 \3/' <<<"$line")"
        e=$(python3 tools/liberty.py energy "$OUT/asap7.cells.json" "$OUT/$name.json" "$OUT/$name.macv.vcd" \
            --cycles "$cyc" --ops 1)
        echo "$blk $gating macv $cyc 0 $macs $reads $e" >>"$RES"
        line=$(run "$name" tb/tb_cell_engine.v rtl/cell/cell_engine.v idle -DMODE=1 -DTOKENS="$TOKENS" -DIDLE="$CYCLES" -DLANES="$l")
        e=$(python3 tools/liberty.py energy "$OUT/asap7.cells.json" "$OUT/$name.json" "$OUT/$name.idle.vcd" \
            --cycles "$CYCLES" --ops 1)
        echo "$blk $gating idle $CYCLES 0 0 0 $e" >>"$RES"
    done
  fi
done

python3 - "$RES" "$SRAM_READ_FJ" <<'EOF'
import json, sys
rows = []
for line in open(sys.argv[1]):
    f = line.split(" ", 7)
    rows.append((f[0], f[1], f[2], int(f[3]), int(f[4]), int(f[5]), int(f[6]), json.loads(f[7])))
sram = float(sys.argv[2])
print("| Block | Clock | Mode | fJ/cycle | clock fJ/cycle | of which gates | flip-flops | ungated | clock gates | cells | area um2 | per unit |")
print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
for blk, g, mode, cyc, flits, macs, reads, e in rows:
    per = ""
    if blk == "router" and flits:
        per = f"{e['fj_per_op'] * cyc / flits:.1f} fJ/hop"
    if blk.startswith("engine") and macs:
        logic = e["fj_per_op"] * cyc / macs
        per = (f"{logic:.1f} fJ/MAC logic + {reads * sram / macs:.1f} SRAM "
               f"({reads} reads, {macs} MACs, {cyc} cycles)")
    print(f"| {blk} | {g} | {mode} | {e['fj_per_op']} | {e['clock_pins_fj']} | {e['clock_gates_fj']} "
          f"| {e['flip_flops']} | {e['ungated_flip_flops']} | {e['clock_gates']} | {e['cells']} "
          f"| {e['area_um2']} | {per} |")
EOF
