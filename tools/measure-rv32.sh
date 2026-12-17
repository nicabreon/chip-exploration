#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Energy and area of the reference RV32I core (rtl/ref/rv32_core.v, stage 6
# B, docs/pembanding.md) on ASAP7, with the method of tools/measure-sys.sh:
# yosys maps it onto ASAP7 (RVT, typical corner), iverilog runs the netlist
# on each program, tools/liberty.py turns the toggles into energy; the
# netlist must give the host build's checksum.
#
# Memories are not synthesised: every instruction fetch, load and store is
# charged as one 32-bit access to a 16 KiB SRAM (230 fJ, docs/energi-sram.md),
# a level-one cache that always hits. The register file is flip-flops.
#
# Env: PROGS (default "sort hash parse"), GATINGS (default "plain gated"),
# MIN_CG, SRAM32_FJ, OUT (default target/rv32-energy). One netlist run
# takes minutes (VCD of 2-5 GB): separate OUTs can run in parallel, then
# concatenate their results.txt for tools/compare-b.py.
set -euo pipefail
cd "$(dirname "$0")/.."
PDK_DIR=${PDK_DIR:-$HOME/.local/share/pdk}
PROGS=${PROGS:-sort hash parse}
GATINGS=${GATINGS:-plain gated}
MIN_CG=${MIN_CG:-4}
SRAM32_FJ=${SRAM32_FJ:-230}
OUT=${OUT:-target/rv32-energy}
mkdir -p "$OUT"
PROGS="$PROGS" tools/build-bench.sh 2>&1 | grep -v 'RWX permissions' >/dev/null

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
    name=rv32-$gating
    cg=""
    if [ "$gating" = gated ]; then
        cg="clockgate -pos ICGx1_ASAP7_75t_R ENA:CLK:GCLK -tie_lo SE -min_net_size $MIN_CG"
    fi
    yosys -q -l "$OUT/$name.log" -p "
        $readlibs
        read_verilog rtl/ref/rv32_core.v
        synth -flatten -top rv32_core
        $cg
        dfflibmap -liberty $SEQ -dont_use DFFHQx4_ASAP7_75t_R -dont_use DFFLQx4_ASAP7_75t_R
        abc $libargs -D 1000
        opt_clean -purge
        tee -o $OUT/$name.stat stat -liberty $SEQ
        write_json $OUT/$name.json
        write_verilog -noattr -norename $OUT/$name.net.v
    " >/dev/null
    python3 tools/liberty.py models "$OUT/asap7.cells.json" "$OUT/$name.json" "$OUT/$name.cells.v"

    for p in $PROGS; do
        iverilog -g2005 -Wno-timescale -o "$OUT/$name.$p.vvp" -DVCD="\"$OUT/$name.$p.vcd\"" \
            -DPROG="\"target/bench/$p.hex\"" tb/tb_rv32.v "$OUT/$name.net.v" "$OUT/$name.cells.v"
        got=$(vvp -n "$OUT/$name.$p.vvp" | grep -E 'checksum|TIMEOUT')
        want=$(cat "target/bench/$p.expect")
        if ! grep -q "checksum $want" <<<"$got"; then
            echo "$name $p: netlist '$got', want $want" >&2
            exit 1
        fi
        read -r cyc ins ir dr dw <<<"$(sed -E 's/cycles ([0-9]+) instret ([0-9]+) ireads ([0-9]+) dreads ([0-9]+) dwrites ([0-9]+).*/\1 \2 \3 \4 \5/' <<<"$got")"
        e=$(python3 tools/liberty.py energy "$OUT/asap7.cells.json" "$OUT/$name.json" "$OUT/$name.$p.vcd" \
            --cycles "$cyc" --ops 1)
        rm -f "$OUT/$name.$p.vcd"
        echo "$gating $p $cyc $ins $ir $dr $dw $e" >>"$RES"
    done
done

python3 - "$RES" "$SRAM32_FJ" <<'EOF'
import json, sys
sram = float(sys.argv[2])
print("| Clock | Program | cycles | instructions | IPC | logic pJ/instr | SRAM pJ/instr | total pJ/instr | program nJ | flip-flops | cells | area um2 |")
print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
for line in open(sys.argv[1]):
    f = line.split(" ", 7)
    g, p = f[0], f[1]
    cyc, ins, ir, dr, dw = (int(x) for x in f[2:7])
    e = json.loads(f[7])
    logic = e["fj_per_op"] * cyc
    s = (ir + dr + dw) * sram
    print(f"| {g} | {p} | {cyc} | {ins} | {ins / cyc:.2f} | {logic / ins / 1000:.2f} | {s / ins / 1000:.2f} "
          f"| {(logic + s) / ins / 1000:.2f} | {(logic + s) / 1e6:.1f} | {e['flip_flops']} | {e['cells']} | {e['area_um2']} |")
EOF
