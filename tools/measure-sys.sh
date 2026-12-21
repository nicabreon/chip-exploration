#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Energy and area of the reference systolic array (rtl/ref/sys_array.v,
# stage 6, docs/comparison.md) on ASAP7, with the method of
# tools/measure-cell.sh: yosys maps it onto ASAP7 (RVT, typical corner,
# flip-flops on DFFHQNx1), iverilog runs the netlist, tools/liberty.py turns
# the toggles into energy; the netlist must give the RTL's checksum and no
# errors.
#
# Variants: plain (no clock gating) and gated (yosys `clockgate`, every
# group of at least MIN_CG flip-flops sharing an enable behind one ICGx1).
# The SRAM is not synthesised: weight rows, input vectors and results
# (read and written back, 4 a line, as an output buffer accumulating over
# input tiles would) are charged with the 128-bit read of docs/sram-energy.md,
# as the cell's weight reads are.
#
# Env: N (array width, default 16), BATCHES (vectors per weight tile,
# default "4 16 64"), TILES (default 6), MIN_CG, GATINGS.
set -euo pipefail
cd "$(dirname "$0")/.."
PDK_DIR=${PDK_DIR:-$HOME/.local/share/pdk}
N=${N:-16}
BATCHES=${BATCHES:-4 16 64}
TILES=${TILES:-6}
MIN_CG=${MIN_CG:-4}
GATINGS=${GATINGS:-plain gated}
SRAM_READ_FJ=${SRAM_READ_FJ:-$(python3 -c 'print(round(1542.36 * 0.35, 1))')}
OUT=target/sys-energy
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

RES="$OUT/results.txt"
: >"$RES"
for gating in $GATINGS; do
    name=sys$N-$gating
    cg=""
    if [ "$gating" = gated ]; then
        cg="clockgate -pos ICGx1_ASAP7_75t_R ENA:CLK:GCLK -tie_lo SE -min_net_size $MIN_CG"
    fi
    yosys -q -l "$OUT/$name.log" -p "
        $readlibs
        read_verilog rtl/ref/sys_array.v
        chparam -set N $N sys_array
        synth -flatten -top sys_array
        $cg
        dfflibmap -liberty $SEQ -dont_use DFFHQx4_ASAP7_75t_R -dont_use DFFLQx4_ASAP7_75t_R
        abc $libargs -D 1000
        opt_clean -purge
        tee -o $OUT/$name.stat stat -liberty $SEQ
        write_json $OUT/$name.json
        write_verilog -noattr -norename $OUT/$name.net.v
    " >/dev/null
    python3 tools/liberty.py models "$OUT/asap7.cells.json" "$OUT/$name.json" "$OUT/$name.cells.v"

    for b in $BATCHES; do
        defs=(-DN="$N" -DBATCH="$b" -DTILES="$TILES")
        iverilog -g2005 -Wno-timescale -o "$OUT/$name.b$b.rtl.vvp" -DVCD="\"$OUT/$name.b$b.rtl.vcd\"" \
            "${defs[@]}" tb/tb_sys_array.v rtl/ref/sys_array.v
        iverilog -g2005 -Wno-timescale -o "$OUT/$name.b$b.vvp" -DGATE -DVCD="\"$OUT/$name.b$b.vcd\"" \
            "${defs[@]}" tb/tb_sys_array.v "$OUT/$name.net.v" "$OUT/$name.cells.v"
        want=$(vvp -n "$OUT/$name.b$b.rtl.vvp" | grep checksum)
        got=$(vvp -n "$OUT/$name.b$b.vvp" | grep checksum)
        rm -f "$OUT/$name.b$b.rtl.vcd"
        if [ "$want" != "$got" ] || ! grep -q 'errors 0 ' <<<"$got"; then
            echo "$name B=$b: netlist '$got', RTL '$want'" >&2
            exit 1
        fi
        read -r cyc macs wr xr outs <<<"$(sed -E 's/cycles ([0-9]+) macs ([0-9]+) wreads ([0-9]+) xreads ([0-9]+) outs ([0-9]+).*/\1 \2 \3 \4 \5/' <<<"$got")"
        e=$(python3 tools/liberty.py energy "$OUT/asap7.cells.json" "$OUT/$name.json" "$OUT/$name.b$b.vcd" \
            --cycles "$cyc" --ops 1)
        rm -f "$OUT/$name.b$b.vcd"
        echo "$gating $b $cyc $macs $wr $xr $outs $e" >>"$RES"
    done
done

python3 - "$RES" "$SRAM_READ_FJ" "$N" <<'EOF'
import json, sys
sram, n = float(sys.argv[2]), int(sys.argv[3])
print("| Clock | Batch | cycles | MACs | MAC/cycle | logic fJ/MAC | SRAM fJ/MAC | total fJ/MAC | flip-flops | cells | area um2 | um2 per MAC/cycle peak |")
print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
for line in open(sys.argv[1]):
    f = line.split(" ", 7)
    g, b, cyc, macs, wr, xr, outs = f[0], int(f[1]), int(f[2]), int(f[3]), int(f[4]), int(f[5]), int(f[6])
    e = json.loads(f[7])
    logic = e["fj_per_op"] * cyc / macs
    # weight rows and vectors read once; results read and written, 4 a line
    lines = wr + xr + 2 * outs / 4
    s = lines * sram / macs
    print(f"| {g} | {b} | {cyc} | {macs} | {macs / cyc:.1f} | {logic:.1f} | {s:.1f} | {logic + s:.1f} "
          f"| {e['flip_flops']} | {e['cells']} | {e['area_um2']} | {e['area_um2'] / (n * n):.1f} |")
EOF
