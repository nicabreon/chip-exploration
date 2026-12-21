#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Energy per operation of systems S0, S0+ and S1 (docs/structured-memory.md).

Usage: dram-energy.py OUT PROG...   (OUT as tools/measure-dram-energy.sh)

Logic (fJ per cycle, measured): the core, the cache controller and the
walker, each from its ASAP7 netlist over a window of the measured stretch
(OUT/BLOCK.PROG.mMARK.energy). Accesses (counted in the core's netlist run,
OUT/core.PROG.mMARK.txt) are priced as below.

SRAM: CACTI 7, 22 nm, itrs-lstp bit cells, itrs-lop periphery, 360 K
(tools/measure-sram.sh), times 0.35 for 7 nm (docs/sram-energy.md):
  16 KiB, 32-bit port: read 658.5 fJ, write 2556.9 fJ
  16 KiB, 512-bit port (a cache line): read 5569.7 fJ, write 12296.7 fJ
  1 KiB, 32-bit port (the tag array is 256 x 19 bits): read 135.9, write 602.2
Instruction fetches and uncached accesses (the 64 KiB on-chip SRAM, the
walker's registers) are priced as 16 KiB 32-bit accesses, as in
tools/measure-rv32.sh.

DRAM, DDR4-2400, one rank of eight x8 devices (Micron MT40A1G8 currents as
gem5's DDR4_2400_8x8 gives them: VDD 1.2 V, IDD0 48 mA, IDD2N 34, IDD3N 43,
IDD4R 135, IDD4W 123, IDD5 250; tRAS 32 ns, tRP 14.16, tBURST 3.332, tRFC
350, tREFI 7.8 us), with the formulas of DRAMPower / Micron TN-40-07:
  activate + precharge  8 x VDD x ((IDD0-IDD3N) tRAS + (IDD0-IDD2N) tRP) = 3439 pJ
  read one 64 B line    8 x VDD x (IDD4R-IDD3N) tBURST                     = 2943 pJ
  write one 64 B line   8 x VDD x (IDD4W-IDD3N) tBURST                     = 2559 pJ
  background            8 x VDD x IDD3N + refresh 8 x VDD x (IDD5-IDD3N) tRFC/tREFI
                        = 412.8 + 89.2 mW = 0.502 nJ per ns
These are the devices' core currents only: the I/O and termination energy
of the bus is not in them (no source at hand), so DDR4 here is a lower bound.
HBM2 for comparison (O'Connor et al., MICRO 2017, table 3): 909 pJ per
activate, 1.51 + 1.17 + 0.80 = 3.48 pJ per bit moved (I/O included), so
1782 pJ per 64 B line; activates counted with our 8 KiB rows, not HBM2's 1 KB.
"""
import json
import re
import sys

S = 0.35
W32_RD, W32_WR = 658.5 * S, 2556.9 * S
LINE_RD, LINE_WR = 5569.7 * S, 12296.7 * S
TAG_RD, TAG_WR = 135.9 * S, 602.2 * S
DDR4_ACT, DDR4_RD, DDR4_WR = 3439e3, 2943e3, 2559e3      # fJ
DDR4_BG = 502e3                                          # fJ per cycle (1 ns)
HBM_ACT, HBM_LINE = 909e3, 512 * 3.48e3

OPS = {"chase": 16384, "chaselin": 16384, "embed": 4096, "hashget": 2048}


def counts(line):
    f = line.split()
    d = {f[i]: int(f[i + 1]) for i in range(1, len(f) - 2, 2)}
    return d


def stretches(out, p):
    """(label, mark, counts) for each measured stretch of program p."""
    if p.startswith("chaselin"):
        txt = open(f"{out}/core.{p}.m1.txt").read()
        ph = re.search(r"^phase (.*)$", txt, re.M).group(1)
        rg = re.search(r"^region (.*)$", txt, re.M).group(1)
        return [("relayout", 1, counts("phase " + ph)), ("walk", 2, counts("region " + rg))]
    txt = open(f"{out}/core.{p}.m1.txt").read()
    rg = re.search(r"^region (.*)$", txt, re.M).group(1)
    return [("", 1, counts("region " + rg))]


def logic(out, b, p, mk):
    try:
        return json.load(open(f"{out}/{b}.{p}.m{mk}.energy"))
    except FileNotFoundError:
        return None


def main():
    out, progs = sys.argv[1], sys.argv[2:]
    rows = []
    for p in progs:
        base = re.sub(r"-(pf|amac|walk)$", "", p)
        n = OPS[base]
        for label, mk, c in stretches(out, p):
            cyc = c["cycles"]
            lc = logic(out, "core", p, mk)["fj_per_op"] * cyc
            ld = logic(out, "dcache", p, mk)["fj_per_op"] * cyc
            w = logic(out, "walker", p, mk)
            lw = w["fj_per_op"] * cyc if w else 0.0
            look = c["dhits"] + c["dmisses"]
            sram_core = c["ireads"] * W32_RD + c["sreads"] * W32_RD + c["swrites"] * W32_WR
            sram_dc = (look * TAG_RD + (look - c["dstores"]) * W32_RD
                       + c["dstores"] * (W32_WR + TAG_WR) + c["pfs"] * TAG_RD
                       + c["cfills"] * (TAG_RD + LINE_WR + TAG_WR)
                       + c["dram_writes"] * LINE_RD + c["cleans"] * TAG_RD)
            dram = (c["dram_acts"] * DDR4_ACT + c["dram_reads"] * DDR4_RD
                    + c["dram_writes"] * DDR4_WR)
            hbm = c["dram_acts"] * HBM_ACT + (c["dram_reads"] + c["dram_writes"]) * HBM_LINE
            chip = lc + ld + lw + sram_core + sram_dc
            bg = cyc * DDR4_BG
            rows.append((p + (" " + label if label else ""), n, cyc, c, lc, ld, lw,
                         sram_core, sram_dc, dram, hbm, chip, bg))

    pj = lambda x, n: f"{x / n / 1000:.1f}"
    print("Energy per operation, pJ (DDR4: device core currents, no bus I/O)")
    print()
    print("| Program | cycles | core logic | core SRAM | cache SRAM | cache logic | walker logic "
          "| on chip | DRAM DDR4 | total DDR4 | DRAM share | total HBM2 | DDR4 background |")
    print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
    for (name, n, cyc, c, lc, ld, lw, sc, sd, dram, hbm, chip, bg) in rows:
        print(f"| {name} | {cyc / n:.1f} | {pj(lc, n)} | {pj(sc, n)} | {pj(sd, n)} | {pj(ld, n)} "
              f"| {pj(lw, n)} | {pj(chip, n)} | {pj(dram, n)} | {pj(chip + dram, n)} "
              f"| {100 * dram / (chip + dram):.0f}% | {pj(chip + hbm, n)} | {pj(bg, n)} |")
    print()
    print("Time and energy together, per operation (EDP = energy x time, lower is better)")
    print()
    print("| Program | ns | dynamic nJ | with background nJ | EDP dynamic nJ.ns | EDP with background nJ.ns |")
    print("| --- | --- | --- | --- | --- | --- |")
    for (name, n, cyc, c, lc, ld, lw, sc, sd, dram, hbm, chip, bg) in rows:
        t = cyc / n
        dyn = (chip + dram) / n / 1e6
        tot = (chip + dram + bg) / n / 1e6
        print(f"| {name} | {t:.1f} | {dyn:.2f} | {tot:.2f} | {dyn * t:.0f} | {tot * t:.0f} |")
    print()
    print("Logic, fJ per cycle over the window, and area")
    print()
    print("| Block | Program | window cycles | fJ/cycle | cells | flip-flops | area um2 |")
    print("| --- | --- | --- | --- | --- | --- | --- |")
    for p in progs:
        for mk in (1, 2):
            for b in ("core", "dcache", "walker"):
                e = logic(out, b, p, mk)
                if e:
                    print(f"| {b} | {p} m{mk} | {e['cycles']} | {e['fj_per_op']} | {e['cells']} "
                          f"| {e['flip_flops']} | {e['area_um2']} |")


if __name__ == "__main__":
    main()
