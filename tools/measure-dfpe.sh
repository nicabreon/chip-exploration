#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Energy of one node firing in the scalar dataflow cell (rtl/cell/df_pe.v,
# stage 6 B, docs/comparison.md) on ASAP7, with the method of
# tools/measure-sys.sh: the loop graph of tb/tb_df_pe.v (20 firings an
# iteration: ALU, copies, steers, a store) runs on the netlist, which must
# give the RTL's checksum and no errors. Tokens loop back inside the cell
# here; a hop through the router is priced separately (docs/kernel.md).
# The SRAM is not synthesised; stores are counted for the caller to charge.
#
# Env: T (task slots, default 32), ITERS (default 200), GATINGS, MIN_CG.
set -euo pipefail
cd "$(dirname "$0")/.."
PDK_DIR=${PDK_DIR:-$HOME/.local/share/pdk}
T=${T:-32}
ITERS=${ITERS:-200}
GATINGS=${GATINGS:-plain gated}
MIN_CG=${MIN_CG:-4}
OUT=target/df-pe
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

iverilog -g2005 -Wno-timescale -o "$OUT/rtl.vvp" -DITERS="$ITERS" tb/tb_df_pe.v rtl/cell/df_pe.v
want=$(vvp -n "$OUT/rtl.vvp" | grep checksum)

RES="$OUT/results.txt"
: >"$RES"
for gating in $GATINGS; do
    name=dfpe$T-$gating
    cg=""
    if [ "$gating" = gated ]; then
        cg="clockgate -pos ICGx1_ASAP7_75t_R ENA:CLK:GCLK -tie_lo SE -min_net_size $MIN_CG"
    fi
    yosys -q -l "$OUT/$name.log" -p "
        $readlibs
        read_verilog rtl/cell/df_pe.v
        chparam -set T $T df_pe
        synth -flatten -top df_pe
        $cg
        dfflibmap -liberty $SEQ -dont_use DFFHQx4_ASAP7_75t_R -dont_use DFFLQx4_ASAP7_75t_R
        abc $libargs -D 1000
        opt_clean -purge
        tee -o $OUT/$name.stat stat -liberty $SEQ
        write_json $OUT/$name.json
        write_verilog -noattr -norename $OUT/$name.net.v
    " >/dev/null
    python3 tools/liberty.py models "$OUT/asap7.cells.json" "$OUT/$name.json" "$OUT/$name.cells.v"
    iverilog -g2005 -Wno-timescale -o "$OUT/$name.vvp" -DITERS="$ITERS" -DVCD="\"$OUT/$name.vcd\"" \
        tb/tb_df_pe.v "$OUT/$name.net.v" "$OUT/$name.cells.v"
    got=$(vvp -n "$OUT/$name.vvp" | grep checksum)
    if [ "$want" != "$got" ] || ! grep -q 'errors 0' <<<"$got"; then
        echo "$name: netlist '$got', RTL '$want'" >&2
        exit 1
    fi
    read -r cyc fir st <<<"$(sed -E 's/cycles ([0-9]+) firings ([0-9]+) stores ([0-9]+).*/\1 \2 \3/' <<<"$got")"
    e=$(python3 tools/liberty.py energy "$OUT/asap7.cells.json" "$OUT/$name.json" "$OUT/$name.vcd" \
        --cycles "$cyc" --ops 1)
    rm -f "$OUT/$name.vcd"
    echo "$gating $cyc $fir $st $e" >>"$RES"
done

python3 - "$RES" <<'EOF'
import json, sys
print("| Clock | cycles | firings | firings/cycle | fJ/firing | flip-flops | cells | area um2 |")
print("| --- | --- | --- | --- | --- | --- | --- | --- |")
for line in open(sys.argv[1]):
    f = line.split(" ", 4)
    g, cyc, fir = f[0], int(f[1]), int(f[2])
    e = json.loads(f[4])
    print(f"| {g} | {cyc} | {fir} | {fir / cyc:.2f} | {e['fj_per_op'] * cyc / fir:.1f} "
          f"| {e['flip_flops']} | {e['cells']} | {e['area_um2']} |")
EOF
