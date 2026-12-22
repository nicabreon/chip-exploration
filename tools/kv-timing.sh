#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# An estimate of the highest clock of the S2 walker, rtl/ref/kv_walker.v, on
# ASAP7 cells (RVT, typical corner): yosys maps the RTL, abc sizes it and
# reports its slowest path between flip-flops. The flip-flop itself (clock to
# output, setup) is added from the library.
#
#   tools/kv-timing.sh                 the whole walker, at SIZES
#   tools/kv-timing.sh pieces          the hash and the bucket comparators alone
#
# SIZES: queue sizes to try, each OQ:FS:LB:QD ("8:8:2:4 16:32:8:16"). The queues
# are flip-flops here, so the real sizes take long; a memory macro would hold
# them in a chip. RTL (rtl/ref/kv_walker.v): the file measured.
#
# What it is not: ASAP7 is a predictive 7 nm library for research, not a
# process one can order; nothing is placed, so wires cost nothing and the
# result is optimistic; the walker cache (memory macros) is not included.
set -euo pipefail
cd "$(dirname "$0")/.."
PDK_DIR=${PDK_DIR:-$HOME/.local/share/pdk}
RTL=${RTL:-rtl/ref/kv_walker.v}
SIZES=${SIZES:-"8:8:2:4 16:32:8:16"}
O=target/kv-timing
mkdir -p "$O"
SEQ=$(ls "$PDK_DIR"/asap7/asap7sc7p5t_SEQ_RVT_TT_*.lib)

# abc maps with the cells of one Liberty file: given several, it keeps the last
[ -s "$O/all.lib" ] || python3 tools/liberty-merge.py "$O/all.lib" \
    "$PDK_DIR"/asap7/asap7sc7p5t_{SIMPLE,INVBUF,AO,OA}_RVT_TT_*.lib

MAP='strash;&get,-n;&dch,-f;&nf,{D};&put;buffer,-c;topo;upsize,{D};dnsize,{D};stime,-p'

# (enables and resets become logic before plain flip-flops, so they count)
measure() {   # name, yosys commands up to the netlist
    local s; s=$(date +%s)
    if ! yosys -p "$2; abc -liberty $O/all.lib -D 100 -script +$MAP" >"$O/$1.log" 2>&1; then
        echo "$1: failed, see $O/$1.log"
        return 1
    fi
    python3 tools/kv-timing.py "$O/$1.log" "$SEQ" "$1" "$(( $(date +%s) - s ))"
}

if [ "${1:-}" = pieces ]; then
    cat >"$O/pieces.v" <<'EOF'
module hash(input [31:0] k, m, output [31:0] y);        // the hash in one cycle
    wire [31:0] a = k + (k << 10), b = a ^ (a >> 6), c = b + (b << 3), d = c ^ (c >> 11);
    assign y = (d + (d << 15)) & m;
endmodule
module hash1(input [31:0] x, output [31:0] y);          // and its three steps
    wire [31:0] a = x + (x << 10); assign y = a ^ (a >> 6);
endmodule
module hash2(input [31:0] x, output [31:0] y);
    wire [31:0] a = x + (x << 3); assign y = a ^ (a >> 11);
endmodule
module hash3(input [31:0] x, m, output [31:0] y);
    assign y = (x + (x << 15)) & m;
endmodule
module clash #(parameter C = 8) (input [C*32-1:0] bk, input [C-1:0] v, wr, input [31:0] b, input w, output reg y);
    integer k;                                          // same bucket as an operation in flight?
    always @(*) begin
        y = 0;
        for (k = 0; k < C; k = k + 1) if (v[k] && bk[k*32 +: 32] == b && (w || wr[k])) y = 1;
    end
endmodule
module clash16(input [511:0] bk, input [15:0] v, wr, input [31:0] b, input w, output y);
    clash #(.C(16)) u(bk, v, wr, b, w, y);
endmodule
EOF
    pids=()
    for m in hash hash1 hash2 hash3 clash clash16; do
        measure $m "read_verilog $O/pieces.v; synth -flatten -top $m" & pids+=($!)
    done
else
    pids=()
    for z in $SIZES; do
        IFS=: read -r oq fs lb qd <<<"$z"
        lg() { local n=0 v=$1; while [ "$v" -gt 1 ]; do v=$((v / 2)); n=$((n + 1)); done; echo $n; }
        measure "walker-$oq-$fs-$lb-$qd" "read_verilog -DSYNTHESIS $RTL;
            chparam -set OQ $oq -set OQW $(lg $oq) -set FS $fs -set FSW $(lg $fs) \
                    -set LB $lb -set LBW $(lg $lb) -set QD $qd -set QW $(lg $qd) kv_walker;
            synth -noshare -noabc -flatten -top kv_walker;
            dfflegalize -cell \$_DFF_P_ 01; opt -fast; write_rtlil $O/walker-$oq-$fs-$lb-$qd.il" & pids+=($!)
    done
fi
rc=0
for p in "${pids[@]}"; do wait "$p" || rc=1; done
exit $rc
