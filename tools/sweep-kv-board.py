#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# How much faster would the board's S2 be with more operations at once?
# Simulates rtl/board/kv_litedram.v with 8, 16 and 32 of them on LiteDRAM's
# own controller and a model of the board's DDR3 (tools/kv-sim-dram.py,
# tb/tb_kv_speed.v), with the six mixes of bench/kvstore.c on its table of 2^18
# keys (bench/kvspeed.c), 8,192 operations from the middle of each mix. Every
# result is checked. BOARD is what the board needs with 8, to compare.
# The lists come through the CPU's coherent DMA port on the board; here a line
# at least every 16 cycles (that port passes one about every 14 to 20), and
# with --fast every 8, as fast as its 64 bits allow.
# Env: LITEX (default ~/litex, for its Python environment), JOBS. iverilog must be
# in PATH. About a minute and a half with 14 jobs.
import argparse, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
ap = argparse.ArgumentParser()
ap.add_argument("-c", default="8,16,32", help="operations at once")
ap.add_argument("-l", default="8", help="lines of the list in flight")
ap.add_argument("-m", default="0,1,2,3,4,5", help="mixes")
ap.add_argument("--fast", action="store_true", help="also with fast lists")
for x in "rfc", "rrd":
    ap.add_argument("--" + x, action="store_true", help="a shorter wait of the DRAM, see tools/kv-sim-dram.py")
a = ap.parse_args()
OUT, N, SKIP = "target/kvspeed" + "-rfc" * a.rfc + "-rrd" * a.rrd, 8192, 1 << 17
MIX = ["GETs, uniform", "GETs, skewed", "10% writes, uniform", "10% writes, skewed", "50% writes, uniform", "50% writes, skewed"]
# kvstore -t 1 -d 8192 2 18 on one NaxRiscv, 2026-12-23: ns for 2^18 operations, the faster of kv and kvpf
BOARD = [67.60e6, 84.23e6, 70.75e6, 69.04e6, 82.24e6, 77.48e6]
LITEX = os.environ.get("LITEX", os.path.expanduser("~/litex"))
JOBS = int(os.environ.get("JOBS", max(1, os.cpu_count() - 2)))
os.makedirs(OUT, exist_ok=True)
subprocess.run([LITEX + "/venv/bin/python", "tools/kv-sim-dram.py"] + ["--rfc"] * a.rfc + ["--rrd"] * a.rrd + [OUT + "/sim_dram.v"], check=True)
subprocess.run(["gcc", "-O2", "-DHOST", "-pthread", "-o", OUT + "/gen", "bench/kvspeed.c"], check=True)


def data(m):
    os.makedirs("%s/m%d" % (OUT, m), exist_ok=True)
    subprocess.run([OUT + "/gen", str(m), str(N), str(SKIP), "%s/m%d" % (OUT, m)], check=True)


def run(job):
    c, m, nl, gap, lat = job
    name = "%s/c%d.l%d.m%d.g%d" % (OUT, c, nl, m, gap)
    par = dict(C=c, CW=max(3, (c - 1).bit_length()), N=N, LGAP=gap, LLAT=lat, NLW=nl.bit_length() - 1)
    subprocess.run(["iverilog", "-g2012", "-s", "tb_kv_speed"] + ["-Ptb_kv_speed.%s=%d" % x for x in par.items()] +
                   ["-o", name + ".vvp", "tb/tb_kv_speed.v", "rtl/board/kv_litedram.v", "rtl/ref/kv_walker.v", OUT + "/sim_dram.v"], check=True)
    out = subprocess.run(["vvp", "-n", name + ".vvp", "+dir=%s/m%d" % (OUT, m)], capture_output=True, text=True).stdout
    os.remove(name + ".vvp")
    ok = re.search(r"(?m)^PASS .*wrong 0$", out)
    print("%s: %s" % (name, (re.search(r"(?m)^(PASS|FAIL).*", out) or [out[-300:]])[0]), file=sys.stderr, flush=True)
    return {k: int(v) / 100 for k, v in re.findall(r"(\w+)_x100 (\d+)", out)} if ok else None


C, NL, M = ([int(x) for x in y.split(",")] for y in (a.c, a.l, a.m))
TOP = [(c, l) for l in NL for c in C]
gaps = [(16, 30)] + ([(8, 0)] if a.fast else [])
jobs = [(c, m, n, g, l) for c, n in sorted(TOP, reverse=True) for m in M for g, l in gaps]
with ThreadPoolExecutor(JOBS) as ex:
    list(ex.map(data, range(6)))
    res = dict(zip(jobs, ex.map(run, jobs)))
if None in res.values():
    sys.exit("sweep-kv-board: a run FAILED")
for g, l in gaps:
    print("lists: a line at least every %d cycles, %d cycles after its data" % (g, l))
    print("million operations a second at 50 MHz, and against the first column (cycles an operation; share of the")
    print("DRAM's peak; operations under way); C/L: C operations at once, L lines of the list in flight")
    print("%-20s %5s | " % ("mix", "board") + " | ".join("%-28s" % ("%d/%d" % x) for x in TOP))
    for m in M:
        cells = []
        for c, n in TOP:
            r = res[c, m, n, g, l]
            cells.append("%5.2f %4.2fx (%4.1f; %2.0f%%; %4.1f)" % (
                50 / r["cycles"], res[TOP[0][0], m, TOP[0][1], g, l]["cycles"] / r["cycles"], r["cycles"],
                100 * (r["beats"] + r["lists"]) / r["cycles"], r["busy"]))
        print("%-20s %5.2f | " % (MIX[m], 2**18 / BOARD[m] * 1e3) + " | ".join(cells))
print("sweep-kv-board: PASS, %d runs of %d operations, no wrong result" % (len(jobs), N))
