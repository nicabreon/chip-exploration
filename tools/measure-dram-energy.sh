#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Energy of systems S0, S0+ and S1 (docs/structured-memory.md), with the method
# of tools/measure-rv32.sh for the logic:
# - the core (rtl/ref/rv32_core.v, clock gated), the data cache's controller
#   (rtl/ref/dcache.v, its SRAMs left as black boxes) and the walker
#   (rtl/ref/walker.v) are mapped onto ASAP7 by yosys;
# - each block, one at a time, replaces its RTL in tb/tb_rv32_dram.v; the
#   program must still give the host's checksum in the same cycles; a VCD of
#   the block over a window of the measured region (VCD_LEN cycles from the
#   mark, or to the end) goes through tools/liberty.py, which gives fJ per
#   cycle;
# - tools/dram-energy.py adds the SRAM and DRAM accesses, counted in the same
#   run, at the prices it lists (CACTI for SRAM, datasheet currents for DRAM).
#
# Env: EPROGS (default: every DRAM program of tools/test-dram.sh), VCD_LEN
# (default 100000), JOBS (default 6), OUT (default target/dram-energy).
# A run with VCD takes minutes; DISK: each VCD is a few GB while it lives.
set -euo pipefail
cd "$(dirname "$0")/.."
PDK_DIR=${PDK_DIR:-$HOME/.local/share/pdk}
EPROGS=${EPROGS:-chase chaselin chaselin-pf embed embed-pf embed-amac hashget hashget-pf hashget-amac hashget-walk}
VCD_LEN=${VCD_LEN:-100000}
JOBS=${JOBS:-6}
OUT=${OUT:-target/dram-energy}
mkdir -p "$OUT"
PROGS="$EPROGS" tools/build-bench.sh 2>&1 | grep -v 'RWX permissions' >/dev/null

LIBS=$(ls "$PDK_DIR"/asap7/asap7sc7p5t_*_RVT_TT_*.lib)
SEQ=$(ls "$PDK_DIR"/asap7/asap7sc7p5t_SEQ_RVT_TT_*.lib)
libargs=""
readlibs=""
for f in $LIBS; do
    libargs="$libargs -liberty $f"
    readlibs="$readlibs read_liberty -lib $f;"
done
python3 tools/liberty.py extract "$OUT/asap7.cells.json" $LIBS >/dev/null

# the SRAMs as black boxes: priced per access in tools/dram-energy.py
cat >"$OUT/sram_bb.v" <<'EOF'
(* blackbox *)
module sram_line #(parameter WORDS = 256, parameter AW = 8, parameter W = 512) (
    input clk, input re, input [AW-1:0] ra, output [W-1:0] rd,
    input [W/8-1:0] wbe, input [AW-1:0] wa, input [W-1:0] wd);
endmodule
EOF

synth() { # name top rtl-file
    yosys -q -l "$OUT/$1.log" -p "
        $readlibs
        read_verilog -lib $OUT/sram_bb.v
        read_verilog $3
        hierarchy -top $2
        synth -flatten -top $2
        clockgate -pos ICGx1_ASAP7_75t_R ENA:CLK:GCLK -tie_lo SE -min_net_size 4
        dfflibmap -liberty $SEQ -dont_use DFFHQx4_ASAP7_75t_R -dont_use DFFLQx4_ASAP7_75t_R
        abc $libargs -D 1000
        opt_clean -purge
        write_json $OUT/$1.json
        write_verilog -noattr -norename $OUT/$1.net.v
    " >/dev/null
    python3 tools/liberty.py models "$OUT/asap7.cells.json" "$OUT/$1.json" "$OUT/$1.cells.v"
}
synth core rv32_core rtl/ref/rv32_core.v
synth dcache dcache rtl/ref/dcache.v
synth walker walker rtl/ref/walker.v

# one run: block program mark
run() {
    local b=$1 p=$2 mk=$3 core=rtl/ref/rv32_core.v dc=rtl/ref/dcache.v wk=rtl/ref/walker.v def="" scope
    case $b in
        core) core="$OUT/core.net.v"; scope=tb_rv32_dram.dut ;;
        dcache) dc="$OUT/dcache.net.v"; def=-DNET_DC; scope=tb_rv32_dram.dc ;;
        walker) wk="$OUT/walker.net.v"; def=-DNET_WK; scope=tb_rv32_dram.wk ;;
    esac
    local tag="$b.$p.m$mk" vcd="$OUT/$b.$p.m$mk.vcd"
    iverilog -g2005 -Wno-timescale -o "$OUT/$tag.vvp" $def \
        -DVCD="\"$vcd\"" -DVCD_SCOPE="$scope" -DVCD_MARK=$mk -DVCD_LEN=$VCD_LEN \
        -DPROG="\"target/bench/$p.hex\"" \
        tb/tb_rv32_dram.v tb/dram_model.v tb/mem_arb.v rtl/ref/sram_line.v \
        "$core" "$dc" "$wk" "$OUT/$b.cells.v"
    vvp -n "$OUT/$tag.vvp" | grep -E '^(all|phase|region|window|TIMEOUT|dcache|walker|mem_arb|dram_model)' >"$OUT/$tag.txt"
    local want w
    want=$(cat "target/bench/$p.expect")
    if ! grep -q "^region .*checksum $want" "$OUT/$tag.txt"; then
        echo "$tag: wrong result" >&2
        cat "$OUT/$tag.txt" >&2
        rm -f "$vcd"
        return 1
    fi
    w=$(awk '/^window/ {print $3}' "$OUT/$tag.txt")
    python3 tools/liberty.py energy "$OUT/asap7.cells.json" "$OUT/$b.json" "$vcd" \
        --cycles "$w" --ops 1 >"$OUT/$tag.energy"
    rm -f "$vcd" "$OUT/$tag.vvp"
    echo "$tag: $(cat "$OUT/$tag.energy")"
}

jobs_list=()
for p in $EPROGS; do
    marks=1
    case $p in chaselin*) marks="1 2" ;; esac
    for mk in $marks; do
        jobs_list+=("core $p $mk" "dcache $p $mk")
        case $p in *-walk) jobs_list+=("walker $p $mk") ;; esac
    done
done
fail=0
for j in "${jobs_list[@]}"; do
    while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n || fail=1; done
    run $j &
done
while [ "$(jobs -rp | wc -l)" -gt 0 ]; do wait -n || fail=1; done
[ $fail = 0 ] || { echo "some runs failed" >&2; exit 1; }
python3 tools/dram-energy.py "$OUT" $EPROGS
