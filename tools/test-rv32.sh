#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Run the stage-6 B programs on the reference RV32I core (RTL) and check each
# checksum against the host build's. Env: PROGS (default "sort hash parse").
set -euo pipefail
cd "$(dirname "$0")/.."
PROGS=${PROGS:-sort hash parse}
PROGS="$PROGS" tools/build-bench.sh 2>&1 | grep -v 'RWX permissions' >/dev/null
OUT=target/bench
fail=0
for p in $PROGS; do
    iverilog -g2005 -Wno-timescale -o "$OUT/$p.rv32.vvp" -DPROG="\"$OUT/$p.hex\"" \
        tb/tb_rv32.v rtl/ref/rv32_core.v
    got=$(vvp -n "$OUT/$p.rv32.vvp" | grep -E 'checksum|TIMEOUT')
    want=$(cat "$OUT/$p.expect")
    if grep -q "checksum $want" <<<"$got"; then
        echo "$p: PASS $got"
    else
        echo "$p: FAIL want $want, got: $got"
        fail=1
    fi
done
exit $fail
