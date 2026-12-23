#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build the DRAM programs of docs/structured-memory.md as static Linux user
# programs for the RV64 Rocket core on the Nexys Video (LiteX SoC), with the
# same tables and queries as on the simulated RV32 core. Each prints its
# checksum and the time of the measured region in nanoseconds; the checksum
# must equal the host build's (NAME.expect).
# Output: target/bench-linux/NAME (program) and NAME.expect.
# Names follow tools/build-bench.sh: -pf adds -DPREFETCH, -amac adds
# -DPREFETCH -DAMAC. Rocket has no prefetch instruction, so a prefetch is a
# plain load into x0 (bench/dram.h); it overlaps misses only if the data
# cache lets the core go on past it.
# -walk uses the walker of tools/soc_nexys_walker.py (-DWALK, in a huge page;
# run it as root); -batch gives it all GETs in one command.
# A further -hp puts the table in a 2 MiB huge page (-DHUGEPAGES).
# CC: a riscv64 Linux cross compiler (default: the one Buildroot built for
# the board's root file system).
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=target/bench-linux
mkdir -p "$OUT"
PROGS=${PROGS:-chase hashget hashget-pf hashget-amac}
CC=${CC:-$HOME/litex/br-rocket/output/host/bin/riscv64-buildroot-linux-musl-gcc}
CFLAGS="-O2 -static -DLINUX"
for p in $PROGS; do
    base=${p%-hp}
    src=$base
    extra=""
    case $base in
    sweep)                             # its .expect: the host's checksums, for tools/sweep-table.py -e
        $CC $CFLAGS -o "$OUT/$p" bench/sweep.c
        gcc -O2 -DHOST -o "$OUT/$p.host" bench/sweep.c
        "$OUT/$p.host" >"$OUT/$p.expect"
        echo "$p: $(grep -c ^SW "$OUT/$p.expect") points"; continue ;;
    kvstore)                           # GET, PUT, DELETE on tables up to 272 MiB, S2 against software
        $CC $CFLAGS -Wall -pthread -o "$OUT/$p" bench/kvstore.c
        gcc -O2 -Wall -DHOST -pthread -o "$OUT/$p.host" bench/kvstore.c
        { "$OUT/$p.host"; "$OUT/$p.host" -t 2; "$OUT/$p.host" 1 18; } >"$OUT/$p.expect"
        echo "$p: $(grep -c ^SW "$OUT/$p.expect") points"; continue ;;
    sweepbig)                          # tables up to 272 MiB; also sweepbig.pc, timed on this PC
        $CC $CFLAGS -DBIG -o "$OUT/$p" bench/sweep.c
        gcc -O2 -DHOST -DBIG -o "$OUT/$p.host" bench/sweep.c
        gcc -O3 -march=native -DHOST -DPC -DBIG -o "$OUT/$p.pc" bench/sweep.c
        "$OUT/$p.host" >"$OUT/$p.expect"
        echo "$p: $(grep -c ^SW "$OUT/$p.expect") points"; continue ;;
    *-pf) src=${base%-pf}; extra="-DPREFETCH" ;;
    *-amac) src=${base%-amac}; extra="-DPREFETCH -DAMAC" ;;
    *-batch) src=${base%-batch}; extra="-DWALK -DBATCH -DHUGEPAGES" ;;
    *-walk) src=${base%-walk}; extra="-DWALK -DHUGEPAGES" ;;
    pmudiag | mlp | walkdiag | batchdiag | jitter | cleandiag | walkstress | walkfloor) $CC $CFLAGS -o "$OUT/$p" "bench/$p.c"; echo "$p: diagnostic"; continue ;;
    esac
    [ "$base" = "$p" ] || extra="$extra -DHUGEPAGES"
    $CC $CFLAGS $extra -o "$OUT/$p" "bench/$src.c"
    gcc -O2 -DHOST $extra -o "$OUT/$p.host" "bench/$src.c"
    "$OUT/$p.host" >"$OUT/$p.expect"
    echo "$p: $(stat -c %s "$OUT/$p") bytes, expect $(cat "$OUT/$p.expect")"
done
