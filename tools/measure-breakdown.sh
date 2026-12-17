#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Where the energy of the clock-gated RV32I core (sort program) and of the
# clock-gated scalar dataflow cell goes, part by part (tools/breakdown.py,
# groups in tools/groups-*.json). The netlists are synthesised exactly as in
# tools/measure-rv32.sh and tools/measure-dfpe.sh, except that register
# names are kept (opt_clean without -purge); their checksums must match the
# RTL's.
#
# Env: DESIGNS (default "rv32 dfpe"), PROG (default sort), MIN_CG.
set -euo pipefail
cd "$(dirname "$0")/.."
PDK_DIR=${PDK_DIR:-$HOME/.local/share/pdk}
DESIGNS=${DESIGNS:-rv32 dfpe}
PROG=${PROG:-sort}
MIN_CG=${MIN_CG:-4}
OUT=target/breakdown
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

synth() { # name, source, top, extra
    yosys -q -l "$OUT/$1.log" -p "
        $readlibs
        read_verilog $2
        $4
        synth -flatten -top $3
        clockgate -pos ICGx1_ASAP7_75t_R ENA:CLK:GCLK -tie_lo SE -min_net_size $MIN_CG
        dfflibmap -liberty $SEQ -dont_use DFFHQx4_ASAP7_75t_R -dont_use DFFLQx4_ASAP7_75t_R
        write_json $OUT/$1.pre.json
        abc $libargs -D 1000
        opt_clean
        tee -o $OUT/$1.stat stat -liberty $SEQ
        write_json $OUT/$1.json
        write_verilog -noattr -norename $OUT/$1.net.v
    " >/dev/null
    python3 tools/liberty.py models "$OUT/asap7.cells.json" "$OUT/$1.json" "$OUT/$1.cells.v"
}

for d in $DESIGNS; do
    case $d in
    rv32)
        tools/build-bench.sh 2>&1 | grep -v 'RWX permissions' >/dev/null
        synth rv32 rtl/ref/rv32_core.v rv32_core ""
        iverilog -g2005 -Wno-timescale -o "$OUT/rv32.vvp" -DVCD="\"$OUT/rv32.vcd\"" \
            -DPROG="\"target/bench/$PROG.hex\"" tb/tb_rv32.v "$OUT/rv32.net.v" "$OUT/rv32.cells.v"
        got=$(vvp -n "$OUT/rv32.vvp" | grep checksum)
        if ! grep -q "checksum $(cat "target/bench/$PROG.expect")" <<<"$got"; then
            echo "rv32 $PROG: netlist '$got'" >&2
            exit 1
        fi
        read -r cyc ins <<<"$(sed -E 's/cycles ([0-9]+) instret ([0-9]+).*/\1 \2/' <<<"$got")"
        echo "== RV32I core, clock-gated, $PROG: $got"
        echo "   (per cycle; per instruction multiply by $cyc / $ins)"
        python3 tools/breakdown.py "$OUT/asap7.cells.json" "$OUT/rv32.json" "$OUT/rv32.vcd" \
            tools/groups-rv32.json --names "$OUT/rv32.pre.json" --cycles "$cyc" --ops 1 | tee "$OUT/rv32.$PROG.txt"
        rm -f "$OUT/rv32.vcd"
        ;;
    dfpe)
        synth dfpe rtl/cell/df_pe.v df_pe "chparam -set T 32 df_pe"
        iverilog -g2005 -Wno-timescale -o "$OUT/dfpe-rtl.vvp" tb/tb_df_pe.v rtl/cell/df_pe.v
        want=$(vvp -n "$OUT/dfpe-rtl.vvp" | grep checksum)
        iverilog -g2005 -Wno-timescale -o "$OUT/dfpe.vvp" -DVCD="\"$OUT/dfpe.vcd\"" \
            tb/tb_df_pe.v "$OUT/dfpe.net.v" "$OUT/dfpe.cells.v"
        got=$(vvp -n "$OUT/dfpe.vvp" | grep checksum)
        if [ "$want" != "$got" ]; then
            echo "dfpe: netlist '$got', RTL '$want'" >&2
            exit 1
        fi
        read -r cyc fir <<<"$(sed -E 's/cycles ([0-9]+) firings ([0-9]+).*/\1 \2/' <<<"$got")"
        echo "== dataflow cell, clock-gated: $got"
        echo "   (per cycle; per firing multiply by $cyc / $fir)"
        python3 tools/breakdown.py "$OUT/asap7.cells.json" "$OUT/dfpe.json" "$OUT/dfpe.vcd" \
            tools/groups-dfpe.json --names "$OUT/dfpe.pre.json" --cycles "$cyc" --ops 1 | tee "$OUT/dfpe.txt"
        rm -f "$OUT/dfpe.vcd"
        ;;
    esac
done
