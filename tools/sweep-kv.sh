#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# System S2 against the others under a mix of GET, PUT and DELETE
# (bench/kvmix.c, docs/structured-memory.md step 9), timed as in
# tools/sweep-ghz.sh: DRAM fixed in nanoseconds, the core, its cache and the
# walker at F GHz (DRAM times in cycles: their 1 GHz value times F).
# Software: plain, prefetch 4 ahead, AMAC with 8 slots and, where the cache
# has 16 MSHRs, 16; the best of these is the reference. Walkers: S1 (GETs at
# the walker, writes by the core with a handover), S2 through its registers
# and S2 in one batch, each without a cache of its own and with one of each
# size in WCACHES lines. Sizes: 8 MSHRs and 8 walker contexts, and 16 of each.
# Env: GHZ (default "1 4"), SIZES ("8 16"), MIXES ("m0 m1 m2"), WCACHES
# ("256"), WGHZ (clocks of the S2 walker and its cache in GHz, each a whole
# fraction of F and behind the queues of tb/wk_bridge.v; default "=", the
# core's clock and no queues), WALKS (the walker programs, "walk kv kvb"), JOBS (default nproc -
# 2), MQ (the controller refuses the S2 walker while MQ requests are
# unfinished, tb/mem_arb.v; default 0, no limit), KEEP=1 (keep runs that already have a right answer: remove those of a
# walker whose RTL has changed).
# Output: target/kvsweep/RUN.txt per simulation, then a table on stdout.
set -euo pipefail
cd "$(dirname "$0")/.."
GHZ=${GHZ:-1 4}
SIZES=${SIZES:-8 16}
MIXES=${MIXES:-m0 m1 m2}
WCACHES=${WCACHES-256}
WALKS=${WALKS:-walk kv kvb}
WGHZ=${WGHZ:-=}
MQ=${MQ:-0}
QX=$([ "$MQ" = 0 ] || echo ".q$MQ")          # part of S2's run names
JOBS=${JOBS:-$(( $(nproc) > 3 ? $(nproc) - 2 : 1 ))}
OUT=target/kvsweep
B=target/kv/bin
mkdir -p "$OUT"
MIXES="$MIXES" bash tools/kv-build.sh >/dev/null

jobs=$OUT/jobs.txt
: >"$jobs"
for f in $GHZ; do
    for s in $SIZES; do
        for m in $MIXES; do
            sw="plain pf4"
            for g in 8 16; do [ "$g" -le "$s" ] && sw="$sw amac$g"; done
            for p in $sw; do echo "$p.$s.$m.$f.0 $p $s $m $f 0 =" >>"$jobs"; done
            for p in $WALKS; do
                for l in 0 $WCACHES; do
                    for w in $WGHZ; do
                        case $p$w in walk=) ;; walk*) continue ;; esac
                        x=$([ "$w" = = ] || echo ".w$w")
                        case $p in kv*) x=$x$QX ;; esac
                        echo "$p.$s.$m.$f.$l$x $p $s $m $f $l $w" >>"$jobs"
                    done
                done
            done
        done
    done
done
rm -f "$OUT"/*.done
one() {   # run name, program, size, mix, GHz, walker cache lines, walker GHz
    local n=$1 p=$2 s=$3 m=$4 f=$5 l=$6 wg=$7 w lw kv=""
    if [ "${KEEP:-0}" = 1 ] && grep -q "^region .*checksum $(cat "$B/$m.want")" "$OUT/$n.txt" 2>/dev/null; then
        touch "$OUT/$n.done"; return 0
    fi
    case $s in 8) w=3 ;; 16) w=4 ;; *) echo "size $s: 8 or 16" >&2; return 1 ;; esac
    case $p in kv*) kv="-DKV -DMQ=$MQ" ;; esac
    if [ "$wg" != = ]; then
        kv="$kv -DWDIV=$(python3 -c "
r = $f / $wg
assert r >= 1 and r == int(r), 'the walker clock must be a whole fraction of the core clock'
print(int(r))")"
    fi
    c() { python3 -c "print(max(1, round($1 * $f)))"; }
    lw=$(python3 -c "print(max(1, ($l - 1).bit_length()))")
    iverilog -g2005 -Wno-timescale -o "$OUT/$n.vvp" $kv -DPROG="\"$B/$p.$m.hex\"" \
        -DT_HIT=$(c 60) -DT_MISS=$(c 100) -DT_RC=$(c 45) -DT_BUS=$(c 4) \
        -DMSHRS=$s -DMW=$w -DWCTX=$s -DWCW=$w -DT_NEAR=0 -DWCACHE=$l -DWCIW=$lw \
        -DMAXCYC=200000000 \
        tb/tb_rv32_dram.v tb/dram_model.v tb/mem_arb.v \
        rtl/ref/rv32_core.v rtl/ref/dcache.v rtl/ref/sram_line.v rtl/ref/walker.v \
        rtl/ref/kv_walker.v rtl/ref/walker_cache.v tb/wk_bridge.v
    vvp -n "$OUT/$n.vvp" | grep -E '^(region|wcache|TIMEOUT|dram_model|walker|kv_walker|mem_arb|cross_fifo|mq)' >"$OUT/$n.txt" || true
    rm -f "$OUT/$n.vvp"
    touch "$OUT/$n.done"
}
export -f one
export OUT B MQ
total=$(wc -l <"$jobs")
t0=$(date +%s)
# the slowest first (4 GHz, S2 builds its table with PUTs), so the end is not one long run
sort -t' ' -k5,5nr "$jobs" | xargs -P "$JOBS" -L 1 bash -c 'one "$@"' _ &
xp=$!
while kill -0 $xp 2>/dev/null; do
    sleep 15
    n=$(find "$OUT" -maxdepth 1 -name '*.done' | wc -l); el=$(( $(date +%s) - t0 ))
    if [ "$n" -gt 0 ]; then eta=$(( el * (total - n) / n )); else eta=-1; fi
    printf '%3d%%  %d/%d runs  %.1f runs/min  ETA %s s\n' $(( 100 * n / total )) "$n" "$total" \
        "$(python3 -c "print($n * 60 / max($el, 1))")" "$eta" >&2
done
wait $xp

python3 - "$OUT" "$B" "$GHZ" "$SIZES" "$MIXES" "$WCACHES" "$WALKS" "$WGHZ" "$QX" <<'EOF'
import re, sys
out, b, ghz, sizes, mixes, wcaches, progs, wghz = sys.argv[1], sys.argv[2], *[a.split() for a in sys.argv[3:9]]
qx = sys.argv[9]
bad = 0
def get(n, m):
    global bad
    t = open(f"{out}/{n}.txt").read()
    want = open(f"{b}/{m}.want").read().strip()
    r = re.search(r"^region cycles (\d+) .*dram_reads (\d+) dram_writes (\d+).* checksum (\w+)", t, re.M)
    if not r or r.group(4) != want:
        bad += 1
        print(f"{n}: WRONG or missing ({t.strip()[:120]})")
        return None
    return int(r.group(1)), int(r.group(2)), int(r.group(3))
Q = 2048
print("# tools/sweep-kv.sh: bench/kvmix.c, 2,048 operations; DRAM fixed in ns, core, cache and")
print("# walker at F GHz; ns per operation, and the speedup over the best software")
print("# mixes (DELETE/PUT of 128): m0 0/0, m1 3/10, m2 13/51; size = MSHRs = walker contexts")
print("# walk = S1 (writes by the core, handover), kv = S2 registers, kvb = S2 batch; cL: own cache of L lines")
if wghz != ["="]:
    print("# @G: the walker and its cache on a clock of G GHz of their own (tb/wk_bridge.v)")
if qx:
    print(f"# the controller refuses S2's walker while {qx[2:]} requests are unfinished (tb/mem_arb.v)")
def label(p, l, w):
    return f"{p}{'' if l == '0' else 'c' + l}{'' if w == '=' else '@' + w}"
conf = [(p, l, w) for p in progs for l in ["0"] + wcaches for w in wghz if p != "walk" or w == "="]
walks = [label(*c) for c in conf]
print("# mix F_GHz size | sw: plain pf4 amac.. best ns | " + " ".join(f"{w}:ns,x,reads" for w in walks))
for m in mixes:
    for f in ghz:
        for s in sizes:
            sw = ["plain", "pf4"] + [f"amac{g}" for g in (8, 16) if g <= int(s)]
            r = {p: get(f"{p}.{s}.{m}.{f}.0", m) for p in sw}
            wr = {}
            for p, l, w in conf:
                wr[label(p, l, w)] = get(f"{p}.{s}.{m}.{f}.{l}{'' if w == '=' else '.w' + w}{qx if p != 'walk' else ''}", m)
            if None in r.values() or None in wr.values():
                continue
            ff = float(f)
            bk = min(r, key=lambda k: r[k][0])
            line = f"{m} {f} {s} | " + " ".join(f"{p}={r[p][0] / ff / Q:.1f}" for p in sw)
            line += f" best={bk} {r[bk][0] / ff / Q:.1f} |"
            for w in walks:
                c, rd, wt = wr[w]
                line += f" {w}={c / ff / Q:.1f},{r[bk][0] / c:.2f},{rd / Q:.2f}"
            print(line)
print(f"# wrong or missing: {bad}")
sys.exit(1 if bad else 0)
EOF
