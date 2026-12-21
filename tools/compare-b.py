#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Stage 6 B table (docs/comparison.md): the decision-heavy programs on the
reference RV32I core against the sea of cells.

Inputs, all measured or computed by the repo's tools:
- target/rv32-energy/results.txt (tools/measure-rv32.sh): core cycles,
  instructions, memory accesses and logic energy on ASAP7;
- target/df-pe/results.txt (tools/measure-dfpe.sh): energy per node firing
  of the scalar dataflow cell and its area;
- tools/dfmodel.py, run here: firings, tokens, memory operations, cycles and
  static nodes of each program as a graph, for 1 and 2 hops a token.

Cell energy = firings x fJ/firing + tokens x hops x hop energy + memory
operations x one 32-bit SRAM access. CPU energy = measured logic + every
fetch, load and store as one 32-bit SRAM access. Same SRAM price for both.
"""
import argparse
import json
import math
import os
import subprocess
import sys


def rows(path, key):
    out = {}
    for line in open(path):
        f = line.split(" ", key)
        out[tuple(f[:key - 1])] = (f[1:key], json.loads(f[key]))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--progs", default="sort hash parse")
    ap.add_argument("--clock", default="gated")
    ap.add_argument("--sram32", type=float, default=230.0)
    ap.add_argument("--hop", type=float, default=140.0, help="fJ per token hop (docs/kernel.md)")
    ap.add_argument("--router", type=float, default=316.05, help="router area um2 (docs/kernel.md)")
    ap.add_argument("--slots", type=int, default=32)
    a = ap.parse_args()
    root = os.path.join(os.path.dirname(__file__), "..")
    os.chdir(root)

    cpu = {}
    for line in open("target/rv32-energy/results.txt"):
        f = line.split(" ", 7)
        cpu[(f[0], f[1])] = ([int(x) for x in f[2:7]], json.loads(f[7]))
    pe = {}
    for line in open("target/df-pe/results.txt"):
        f = line.split(" ", 4)
        pe[f[0]] = ([int(x) for x in f[1:4]], json.loads(f[4]))
    (pcyc, pfir, _), pe_e = pe[a.clock]
    fire_fj = pe_e["fj_per_op"] * pcyc / pfir
    cell_area = pe_e["area_um2"] + a.router

    print(f"Cell: {fire_fj:.0f} fJ per firing ({a.clock}), {pe_e['area_um2']} um2 + router {a.router} um2; "
          f"hop {a.hop:.0f} fJ; SRAM 32-bit {a.sram32:.0f} fJ\n")
    print("| Program | Machine | cycles | relative time | operations | nJ | relative energy | logic area um2 |")
    print("| --- | --- | --- | --- | --- | --- | --- | --- |")
    for p in a.progs.split():
        (cyc, ins, ir, dr, dw), e = cpu[(a.clock, p)]
        cpu_nj = (e["fj_per_op"] * cyc + (ir + dr + dw) * a.sram32) / 1e6
        cpu_area = e["area_um2"]
        print(f"| {p} | RV32I in-order | {cyc} | 1.00 | {ins} instructions | {cpu_nj:.1f} | 1.00 | {cpu_area:.0f} |")
        for h in (1, 2):
            r = json.loads(subprocess.check_output(
                [sys.executable, "tools/dfmodel.py", f"target/bench/{p}.bin", f"target/bench/{p}.dis",
                 "--hops", str(h)]))
            nj = (r["firings"] * fire_fj + r["tokens"] * h * a.hop + r["mem"] * a.sram32) / 1e6
            cells = math.ceil(r["static_nodes"] / a.slots)
            print(f"| {p} | cells, {h} hop{'s' if h > 1 else ''} | {r['cycles']} | {r['cycles'] / cyc:.2f} "
                  f"| {r['firings']} firings ({r['steer']} steer, {r['copy']} copy) | {nj:.1f} "
                  f"| {nj / cpu_nj:.2f} | {cells * cell_area:.0f} ({cells} cells) |")


if __name__ == "__main__":
    sys.exit(main())
