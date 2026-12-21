#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Read energy of a cell's local SRAM (docs/sram-energy.md), from CACTI 7.
#
# CACTI is not in the repository (its licence forbids selling it, so it
# stays a local tool). CACTI_DIR (default ~/.local/src/cacti) must hold a
# built `cacti` and its sample `cache.cfg`; this script takes that sample
# as the base and changes only the keys below, because CACTI crashes on
# some configurations written from scratch.
#
# Each line: technology, bit cell / periphery type, temperature, size, read
# width, then CACTI's dynamic read energy per access (pJ), access time (ns),
# area (um2) and leakage of the bank (mW). TEMP_K sets the temperature.
set -euo pipefail
cd "$(dirname "$0")/.."
CACTI_DIR=${CACTI_DIR:-$HOME/.local/src/cacti}
OUT=target/sram
mkdir -p "$OUT"
OUT=$(realpath "$OUT")

TECHS=${TECHS:-"0.022 0.032 0.045"}
# Bit cell / periphery transistor types.
CELLS=${CELLS:-"itrs-hp/itrs-hp itrs-lop/itrs-lop itrs-lstp/itrs-lop"}
SIZES=${SIZES:-"1024 4096 16384 65536"}
WIDTHS=${WIDTHS:-"32 64 128"}
TEMP_K=${TEMP_K:-360}

run() { # tech cell/periphery size width_bits
    local cell=${2%/*} periph=${2#*/}
    local tag="t$1-$cell-$periph-$3-$4-${TEMP_K}K"
    local cfg="$OUT/$tag.cfg" res="$OUT/$tag.txt"
    local bytes=$(($4 / 8))
    sed -e "s/^-technology (u) .*/-technology (u) $1/" \
        -e "s/^-size (bytes) .*/-size (bytes) $3/" \
        -e "s/^-block size (bytes) .*/-block size (bytes) $bytes/" \
        -e "s/^-output\/input bus width .*/-output\/input bus width $4/" \
        -e 's/^-associativity .*/-associativity 1/' \
        -e 's/^-cache type .*/-cache type "ram"/' \
        -e 's/^-Add ECC .*/-Add ECC - "false"/' \
        -e "s/^-operating temperature (K) .*/-operating temperature (K) $TEMP_K/" \
        -e "s/^-Data array cell type .*/-Data array cell type - \"$cell\"/" \
        -e "s/^-Data array peripheral type .*/-Data array peripheral type - \"$periph\"/" \
        -e "s/^-Tag array cell type .*/-Tag array cell type - \"$cell\"/" \
        -e "s/^-Tag array peripheral type .*/-Tag array peripheral type - \"$periph\"/" \
        -e 's/^-design objective (weight delay, dynamic power, leakage power, cycle time, area) .*/-design objective (weight delay, dynamic power, leakage power, cycle time, area) 0:100:0:0:0/' \
        -e 's/^-deviate (delay, dynamic power, leakage power, cycle time, area) .*/-deviate (delay, dynamic power, leakage power, cycle time, area) 100000:10:100000:100000:100000/' \
        -e 's/^-Optimize ED or ED^2 .*/-Optimize ED or ED^2 (ED, ED^2, NONE): "NONE"/' \
        "$CACTI_DIR/cache.cfg" >"$cfg"
    (cd "$CACTI_DIR" && ./cacti -infile "$cfg") >"$res" 2>&1 || true
    local e t a l
    e=$(awk -F: '/Total dynamic read energy per access/ {print $2 * 1000; exit}' "$res")
    t=$(awk -F: '/Access time \(ns\)/ {print $2 + 0; exit}' "$res")
    a=$(awk -F: '/Cache height x width \(mm\)/ {split($2, d, "x"); print d[1] * d[2] * 1e6; exit}' "$res")
    l=$(awk -F: '/Total leakage power of a bank/ {print $2 + 0; exit}' "$res")
    echo "$1 $2 $TEMP_K $3 $4 ${e:-FAIL} ${t:-FAIL} ${a:-FAIL} ${l:-FAIL}"
}

echo "# tech cell/periphery temp_K bytes width_bits read_pJ access_ns area_um2 leak_mW"
for t in $TECHS; do
    for c in $CELLS; do
        for s in $SIZES; do
            for w in $WIDTHS; do
                run "$t" "$c" "$s" "$w"
            done
        done
    done
done
