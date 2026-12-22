#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Does the walker's lead hold at a higher clock? The S0/S0+/S1 simulation of
# docs/structured-memory.md (tb/tb_rv32_dram.v) is run with the DRAM fixed in
# nanoseconds and the core, cache and walker at F GHz: every DRAM time in
# cycles is its 1 GHz default times F (T_HIT 60, T_MISS 100, T_RC 45, T_BUS 4).
# At each point the software is given its best chance: plain hashget,
# prefetch 2, 4, 8 and 16 GETs ahead, and AMAC with 8 slots and, where the
# cache has 16 MSHRs, 16. Two sizes: 8 MSHRs and 8 walker contexts (as in the
# notes), and 16 of each. The walker runs without a cache of its own and with
# one of each size in WCACHES lines (rtl/ref/walker_cache.v).
# Env: GHZ (default "0.5 1 2 3 4"), SIZES (default "8 16"), WCACHES (default
# "32 128 256", 64-byte lines; "" for none), JOBS (parallel
# simulations, default nproc - 2), KEEP=1 (keep runs that already have a
# right answer in target/ghz, run only the rest).
# Output: target/ghz/RUN.txt per simulation, then a table on stdout.
set -euo pipefail
cd "$(dirname "$0")/.."
GHZ=${GHZ:-0.5 1 2 3 4}
SIZES=${SIZES:-8 16}
WCACHES=${WCACHES-32 128 256}
JOBS=${JOBS:-$(( $(nproc) > 3 ? $(nproc) - 2 : 1 ))}
OUT=target/ghz
B=$OUT/bin
mkdir -p "$B"
CC=${CC:-riscv64-unknown-elf-gcc}
CFLAGS="-march=rv32i -mabi=ilp32 -O2 -ffreestanding -fno-builtin -nostdlib -nostartfiles"

build() {   # name, flags
    $CC $CFLAGS $2 -Wl,--no-warn-rwx-segments -T bench/link.ld -o "$B/$1.elf" bench/crt0.S bench/hashget.c -lgcc
    riscv64-unknown-elf-objcopy -O binary "$B/$1.elf" "$B/$1.bin"
    python3 - "$B/$1.bin" "$B/$1.hex" <<'EOF'
import struct, sys
b = open(sys.argv[1], "rb").read()
b += bytes(-len(b) % 4)
with open(sys.argv[2], "w") as f:
    for i in range(0, len(b), 4):
        f.write("%08x\n" % struct.unpack("<I", b[i:i + 4])[0])
EOF
}
gcc -O2 -DHOST -o "$B/host" bench/hashget.c
WANT=$("$B/host")
build plain ""
build walk "-DWALK"
for d in 2 4 8 16; do build pf$d "-DPREFETCH -DDIST=${d}u"; done
for s in $SIZES; do build amac$s "-DPREFETCH -DAMAC -DG=${s}u"; done

# the job list: run name, program, size, GHz, walker cache lines
jobs=$OUT/jobs.txt
: >"$jobs"
progs() {   # size -> the programs run on it: AMAC with every slot count up to it
    local a="" g
    for g in $SIZES; do [ "$g" -le "$1" ] && a="$a amac$g"; done
    echo "plain pf2 pf4 pf8 pf16$a walk"
}
for f in $GHZ; do
    for s in $SIZES; do
        for p in $(progs "$s"); do
            echo "$p.$s.$f $p $s $f 0" >>"$jobs"
        done
        for l in $WCACHES; do
            echo "walkc$l.$s.$f walk $s $f $l" >>"$jobs"
        done
    done
done
rm -f "$OUT"/*.done
one() {   # run name, program, size, GHz, walker cache lines
    local n=$1 p=$2 s=$3 f=$4 l=$5 w lw
    if [ "${KEEP:-0}" = 1 ] && grep -q "^region .*checksum $WANT" "$OUT/$n.txt" 2>/dev/null; then
        touch "$OUT/$n.done"; return 0
    fi
    case $s in 8) w=3 ;; 16) w=4 ;; *) echo "size $s: 8 or 16" >&2; return 1 ;; esac
    c() { python3 -c "import sys; print(max(1, round($1 * $f)))"; }
    lw=$(python3 -c "print(max(1, ($l - 1).bit_length()))")
    iverilog -g2005 -Wno-timescale -o "$OUT/$n.vvp" -DPROG="\"$B/$p.hex\"" \
        -DT_HIT=$(c 60) -DT_MISS=$(c 100) -DT_RC=$(c 45) -DT_BUS=$(c 4) \
        -DMSHRS=$s -DMW=$w -DWCTX=$s -DWCW=$w -DT_NEAR=0 -DWCACHE=$l -DWCIW=$lw \
        tb/tb_rv32_dram.v tb/dram_model.v tb/mem_arb.v \
        rtl/ref/rv32_core.v rtl/ref/dcache.v rtl/ref/sram_line.v rtl/ref/walker.v \
        rtl/ref/walker_cache.v
    vvp -n "$OUT/$n.vvp" | grep -E '^(region|wcache|TIMEOUT|dram_model)' >"$OUT/$n.txt" || true
    rm -f "$OUT/$n.vvp"
    touch "$OUT/$n.done"
}
export -f one
export OUT B WANT
total=$(wc -l <"$jobs")
t0=$(date +%s)
xargs -P "$JOBS" -L 1 bash -c 'one "$@"' _ <"$jobs" &
xp=$!
while kill -0 $xp 2>/dev/null; do
    sleep 15
    n=$(find "$OUT" -maxdepth 1 -name '*.done' | wc -l); el=$(( $(date +%s) - t0 ))
    if [ "$n" -gt 0 ]; then eta=$(( el * (total - n) / n )); else eta=-1; fi
    printf '%3d%%  %d/%d runs  %.1f runs/min  ETA %s s\n' $(( 100 * n / total )) "$n" "$total" \
        "$(python3 -c "print($n * 60 / max($el, 1))")" "$eta" >&2
done
wait $xp

python3 - "$OUT" "$WANT" "$GHZ" "$SIZES" "$WCACHES" <<'EOF'
import re, sys
out, want, ghz, sizes = sys.argv[1], sys.argv[2], sys.argv[3].split(), sys.argv[4].split()
wcaches = sys.argv[5].split()
bad = 0
def cyc(n):
    global bad
    t = open(f"{out}/{n}.txt").read()
    m = re.search(r"^region cycles (\d+) .*checksum (\w+)", t, re.M)
    if not m or m.group(2) != want:
        bad += 1
        print(f"{n}: WRONG or missing ({t.strip()[:120]})")
        return None
    return int(m.group(1))
print(f"# tools/sweep-ghz.sh: hashget, 2,048 GETs, checksum {want}; DRAM fixed in ns,")
print("# core, cache and walker at F GHz; cycles of the measured region")
print("# size = MSHRs of the cache = contexts of the walker; AMACn: n slots; walkcL: the")
print("# walker with a cache of L 64-byte lines; '-': not run")
amacs = [f"amac{g}" for g in sizes]
walks = ["walk"] + [f"walkc{l}" for l in wcaches]
cols = ["plain", "pf2", "pf4", "pf8", "pf16"] + amacs + walks
print("# F_GHz size " + " ".join(cols) + " | best_sw ns_per_GET_sw"
      + "".join(f" {w}:ns,speedup" for w in walks))
for s in sizes:
    for f in ghz:
        run = [p for p in cols if not p.startswith("amac") or int(p[4:]) <= int(s)]
        r = {p: cyc(f"{p}.{s}.{f}") for p in run}
        if None in r.values():
            continue
        sw = {k: v for k, v in r.items() if not k.startswith("walk")}
        bk = min(sw, key=sw.get)
        ff = float(f)
        print(f"{f} {s} " + " ".join(str(r[p]) if p in r else "-" for p in cols)
              + f" | {bk} {sw[bk] / ff / 2048:.1f}"
              + "".join(f" {r[w] / ff / 2048:.1f},{sw[bk] / r[w]:.2f}" for w in walks))
print(f"# wrong or missing: {bad}")
sys.exit(1 if bad else 0)
EOF
