#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Simulates the board's walker (rtl/board/walker_litedram.v with walk_batch.v
# and rtl/ref/walker.v) in tb/tb_walker_litedram.v: GETs through the registers
# and batches of 1 to 1024 GETs, against a model of 8 DRAM banks and one of
# the AXI memory. Then plants one fault at a time in the RTL and requires that
# the testbench notices each. All runs at once, a few seconds.
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
W, B = "rtl/board/walker_litedram.v", "rtl/board/walk_batch.v"
FAULTS = [   # name, file, text, its replacement
    ("bridge: command lost under stall", W, "wire            pop = q_h != q_t && (!v || cmd_ready[g]);", "wire            pop = q_h != q_t;"),
    ("bridge: wrong slot in the line", W, "<< (bt[1:0] * 128)", "<< (0 * 128)"),
    ("bridge: address without bank", W, "g[BB-1:0], c[BANK_LSB-1:0]", "3'd0, c[BANK_LSB-1:0]"),
    ("bridge: tag of the wrong bank", W, "if (back[k]) bt = bt | back_tag[k*7 +: 7];", "if (back[k]) bt = bt | back_tag[0 +: 7];"),
    ("batch: slot ignores earlier GETs", B, "tag[4:0] - seq0[4:0]", "tag[4:0]"),
    ("batch: done before the answer", B, "{bdone[27:0], 4'd0} : n", "{wl[27:0], 4'd0} : n"),
    ("batch: third line too early", B, "kl - issued[31:4] < 2", "kl - issued[31:4] < 3"),
]
OUT = "target/tb"
os.makedirs(OUT, exist_ok=True)


def run(i, fault):
    files = {W: W, B: B}
    if fault:
        _, path, old, new = fault
        text = open(path).read()
        if text.count(old) != 1:
            return "NO VERDICT: the text to change is not in " + path
        files[path] = "%s/fault%d.v" % (OUT, i)
        with open(files[path], "w") as f:
            f.write(text.replace(old, new))
    vvp = "%s/walker%d.vvp" % (OUT, i)
    subprocess.run(["iverilog", "-g2005", "-Wno-timescale", "-s", "tb_walker_litedram", "-o", vvp, "tb/tb_walker_litedram.v",
                    files[W], files[B], "rtl/ref/walker.v"], check=True)
    out = subprocess.run(["vvp", "-n", vvp], capture_output=True, text=True, timeout=300).stdout.splitlines()
    fails = [x for x in out if x.startswith("FAIL")]
    passes = [x for x in out if x.startswith("PASS")]
    return fails[0] if fails else "\n  ".join(passes) if len(passes) == 2 else "NO VERDICT"


with ThreadPoolExecutor(os.cpu_count()) as ex:
    good, *found = ex.map(run, range(len(FAULTS) + 1), [None] + FAULTS)
ok = good.startswith("PASS")
print("as written:\n  " + good)
for fault, result in zip(FAULTS, found):
    caught = result.startswith("FAIL")
    ok &= caught
    print("%-34s %s (%s)" % (fault[0], "caught" if caught else "MISSED", result.splitlines()[0]))
print("test-walker-board: " + ("PASS" if ok else "FAIL"))
sys.exit(not ok)
