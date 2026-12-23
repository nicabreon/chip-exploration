#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# How fast is the board's S2 when its lists go through the real coherent DMA
# port? tools/sweep-kv-board.py has a simple model of that port; here S2 stands
# behind the generated NaxRiscv with its L2 (the cores loop), both on LiteDRAM's
# controller and a DDR3 model with the right refresh wait (tb/tb_kv_nax.v), on
# the table of 2^18 keys of bench/kvstore.c, 2,048 operations of each mix.
# Every result is checked.
# Run it after tools/rocket-soc.sh with CPU=naxriscv, an L2 and nax-dma8.scala.
# Env: SOC (default nax16) or NETLIST, C and LINES (operations at once and lines
# of the list, default 16 and 8), MIXES (default "0 1 2 3 4 5"), JOBS, LITEX.
# iverilog must be in PATH. About two minutes with 6 jobs.
set -euo pipefail
cd "$(dirname "$0")/.."
LITEX=${LITEX:-$HOME/litex}
V=$LITEX/src/pythondata-cpu-naxriscv/pythondata_cpu_naxriscv/verilog
B=$LITEX/rocket-${SOC:-nax16}/build/digilent_nexys_video/gateware
NETLIST=${NETLIST:-$V/$(grep -oE 'NaxRiscvLitex_[0-9a-f]+' "$B/digilent_nexys_video.v" | head -1).v}
export C=${C:-16} LINES_=${LINES:-8} OUT=target/kvnax NAX
NAX=$(basename "$NETLIST" .v)
case $C in 8) CW=3 ;; 16) CW=4 ;; 32) CW=5 ;; *) echo "C: 8, 16 or 32" >&2; exit 2 ;; esac
case $LINES_ in 4) NLW=2 ;; 8) NLW=3 ;; *) echo "LINES: 4 or 8" >&2; exit 2 ;; esac
mkdir -p "$OUT"
"$LITEX/venv/bin/python" tools/kv-sim-dram.py --rfc "$OUT/sim_dram.v"
python3 -I tools/nax-sim-init.py "$NETLIST" "$V/Ram_1w_1rs_Generic.v" "$V/Ram_1w_1ra_Generic.v" "$OUT/nax-sim.v"
gcc -O2 -DHOST -pthread -o "$OUT/gen" bench/kvspeed.c
export VVP=$OUT/c$C.l$LINES_.vvp
iverilog -g2012 -DNAX="$NAX" -s tb_kv_nax -Ptb_kv_nax.C="$C" -Ptb_kv_nax.CW="$CW" -Ptb_kv_nax.NLW="$NLW" -o "$VVP" \
    tb/tb_kv_nax.v rtl/board/kv_litedram.v rtl/ref/kv_walker.v "$OUT/sim_dram.v" "$OUT/nax-sim.v"
one() {
    mkdir -p "$OUT/m$1"
    "$OUT/gen" "$1" 8192 131072 "$OUT/m$1"
    vvp -n "$VVP" "+dir=$OUT/m$1" | grep -E '^(PASS|FAIL|operation)' | sed "s/^/mix $1: /"
}
export -f one
# shellcheck disable=SC2086
printf '%s\n' ${MIXES:-0 1 2 3 4 5} | xargs -P "${JOBS:-6}" -I{} bash -c 'one {}' | sort | tee "$OUT/log.txt" |
    sed -E 's/PASS C ([0-9]+) lines ([0-9]+) cycles_x100 ([0-9]+) busy.*list_latency ([0-9]+).*/\1 \2 \3 \4/' |
    awk '$3 ~ /^[0-9]+$/ {printf "%s %s %s operations, %s lines: %5.2f cycles an operation, %.2f million a second at 50 MHz, a line of the list after %d cycles\n", $1, $2, $3, $4, $5 / 100, 5000 / $5, $6; next} {print}'
n=$(set -- ${MIXES:-0 1 2 3 4 5}; echo $#)
[ "$(grep -c ' PASS .* wrong 0$' "$OUT/log.txt")" = "$n" ] && ! grep -q FAIL "$OUT/log.txt" ||
    { echo "sweep-kv-nax: FAIL"; exit 1; }
echo "sweep-kv-nax: PASS, $n mixes, no wrong result"
