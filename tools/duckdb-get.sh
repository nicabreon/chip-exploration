#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Prepares tools/duckdb-sample.py: the official DuckDB 2.0.1 program (MIT licence, 24 MB,
# checksum below) in ~/downloads/duckdb-2.0.1, its TPC-H extension (9 MB, fetched and
# signature-checked by DuckDB itself), the sampler, and the data in target/duckdb (TPC-H
# with 5 and 10 GB of raw data, and two tables for pure joins). Needs about 6 GB of disk.
set -e
cd "$(dirname "$0")/.."
D=${DUCKDB:-$HOME/downloads/duckdb-2.0.1}
T=target/duckdb
mkdir -p "$D/cli" "$D/ext" $T
if [ ! -x "$D/cli/duckdb" ]; then
    curl -sSL --fail -o "$D/cli.tar.gz" https://github.com/duckdb/duckdb/releases/download/v2.0.1/duckdb-cli-linux-amd64.tar.gz
    echo "b676268be4d39e4e41a904442c9796c9914e645cc085c7505f048f2c992b5eca  $D/cli.tar.gz" | sha256sum -c -
    tar xzf "$D/cli.tar.gz" -C "$D/cli"
fi
gcc -O2 -Wall -Wextra -o $T/sample-ip tools/sample-ip.c
for sf in 5 10; do
    [ -e $T/tpch$sf.db ] || "$D/cli/duckdb" $T/tpch$sf.db -c "set extension_directory='$D/ext'; install tpch; load tpch; call dbgen(sf=$sf); checkpoint;"
done
# 10 million rows with scattered 64-bit keys in an order of their own, and 30 million keys to
# look up: k is always found, k2 about half the time
[ -e $T/joins.db ] || "$D/cli/duckdb" $T/joins.db -c "
create table build as select hash(i) as k, (i*7)::int as a, (i*11)::int as b, (i*13)::int as c, (i*17)::int as d
  from range(10000000) t(i) order by hash(i+1);
create table probe as select hash(r) as k, hash(r*2) as k2, v from (select (random()*9999999)::bigint as r, i::int as v from range(30000000) t(i));
checkpoint;"
ls -l $T/*.db
