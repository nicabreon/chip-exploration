#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Energy of the bare compute of one RV32I instruction: the core's ALU alone
# (rtl/ref/alu_stage.v) between input and output registers, on ASAP7, with
# the method of tools/measure-dfpe.sh. tb/tb_alu_stage.v feeds a random
# function and random 32-bit operands every cycle, so the result is an upper
# bound on what a program's operands toggle. The netlist must give the RTL's
# checksum.
#
# Env: N (operations, default 4000; must match tb/tb_alu_stage.v).
set -euo pipefail
cd "$(dirname "$0")/.."
PDK_DIR=${PDK_DIR:-$HOME/.local/share/pdk}
N=${N:-4000}
OUT=target/alu-stage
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

yosys -q -l "$OUT/alu.log" -p "
    $readlibs
    read_verilog rtl/ref/alu_stage.v
    synth -flatten -top alu_stage
    dfflibmap -liberty $SEQ -dont_use DFFHQx4_ASAP7_75t_R -dont_use DFFLQx4_ASAP7_75t_R
    abc $libargs -D 1000
    opt_clean -purge
    tee -o $OUT/alu.stat stat -liberty $SEQ
    write_json $OUT/alu.json
    write_verilog -noattr -norename $OUT/alu.net.v
" >/dev/null
python3 tools/liberty.py models "$OUT/asap7.cells.json" "$OUT/alu.json" "$OUT/alu.cells.v"

iverilog -g2005 -Wno-timescale -o "$OUT/rtl.vvp" tb/tb_alu_stage.v rtl/ref/alu_stage.v
iverilog -g2005 -Wno-timescale -DVCD="\"$OUT/alu.vcd\"" -o "$OUT/net.vvp" \
    tb/tb_alu_stage.v "$OUT/alu.net.v" "$OUT/alu.cells.v"
want=$(vvp -n "$OUT/rtl.vvp" | grep checksum)
got=$(vvp -n "$OUT/net.vvp" | grep checksum)
if [ "$want" != "$got" ]; then
    echo "netlist '$got', RTL '$want'" >&2
    exit 1
fi
e=$(python3 tools/liberty.py energy "$OUT/asap7.cells.json" "$OUT/alu.json" "$OUT/alu.vcd" \
    --cycles "$N" --ops 1)
rm -f "$OUT/alu.vcd"
echo "$got $e" >"$OUT/results.txt"
python3 - "$OUT/results.txt" <<'EOF'
import json, sys
line = open(sys.argv[1]).read()
e = json.loads(line[line.index("{"):])
print(f"{line[:line.index('{')].strip()}: {e['fj_per_op']:.1f} fJ per operation, "
      f"{e['area_um2']} um2, {e['flip_flops']} flip-flops")
EOF
