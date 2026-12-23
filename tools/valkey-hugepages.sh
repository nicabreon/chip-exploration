#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# How much do 2 MiB pages alone help Valkey? Two unchanged servers with the session data
# of docs/valkey-plan.md, one of them with jemalloc asking for huge pages; commands in
# pipelines of 16, uniform keys, three runs each in turn. Needs tools/valkey-build.sh and
# "madvise" or "always" in /sys/kernel/mm/transparent_hugepage/enabled. Half a minute.
set -euo pipefail
cd "$(dirname "$0")/.."
src=${VALKEY:-$HOME/downloads/valkey-9.2.2}/valkey-9.2.2/src load=target/valkey/valkeyload keys=5000000
opt=(--bind 127.0.0.1 --save "" --logfile /dev/null --disable-thp no)
"$src/valkey-server" --port 7311 "${opt[@]}" > /dev/null & a=$!
JE_MALLOC_CONF="thp:always,metadata_thp:always" "$src/valkey-server" --port 7312 "${opt[@]}" > /dev/null & b=$!
trap 'kill $a $b 2> /dev/null' EXIT
sleep 0.5
for p in 7311 7312; do $load $p load session $keys > /dev/null 2>&1; done
echo "in huge pages: usual $(awk '/AnonHuge/{print $2}' /proc/$a/smaps_rollup) KiB, huge $(awk '/AnonHuge/{print $2}' /proc/$b/smaps_rollup) KiB"
for io in 1 4; do
    declare -A got=()
    for p in 7311 7312; do "$src/valkey-cli" -p $p config set io-threads $io > /dev/null; done
    for _ in 1 2 3; do
        for p in 7311 7312; do got[$p]+=" $($load $p run session $keys u 16 48 6 1 | awk '{if ($3) exit 1; printf "%d", $1 / $2 / 1000}')"; done
    done
    echo "io-threads $io, thousand commands/s: usual pages${got[7311]}, huge pages${got[7312]}"
done
