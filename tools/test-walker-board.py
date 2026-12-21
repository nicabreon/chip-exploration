#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Simulates the board's walker (rtl/board/walker_litedram.v with walk_batch.v
# and rtl/ref/walker.v) in tb/tb_walker_litedram.v: GETs through the registers
# and batches of 1 to 1024 GETs, sums of table rows, against a model of 8 DRAM banks and one of
# the AXI memory; and walk_clean.v alone in tb/tb_walk_clean.v against a random
# cache, hub and DRAM (8 seeds, half of them with short
# ranges; Rocket's hub and NaxRiscv's). Then plants one fault at a time in the RTL and
# requires that the testbench notices each. All runs at once, about two minutes.
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
W, B, C, R = "rtl/board/walker_litedram.v", "rtl/board/walk_batch.v", "rtl/board/walk_clean.v", "rtl/ref/walker.v"
SEEDS = 8
FAULTS = [   # name, file, text, its replacement; those in C run in tb_walk_clean
    ("bridge: command lost under stall", W, "wire            pop = q_h != q_t && (!v || cmd_ready[g]);", "wire            pop = q_h != q_t;"),
    ("bridge: wrong slot in the line", W, "<< (bt[1:0] * 128)", "<< (0 * 128)"),
    ("bridge: address without bank", W, "g[BB-1:0], c[BANK_LSB-1:0]", "3'd0, c[BANK_LSB-1:0]"),
    ("bridge: tag of the wrong bank", W, "if (back[k]) bt = bt | back_tag[k*7 +: 7];", "if (back[k]) bt = bt | back_tag[0 +: 7];"),
    ("batch: slot ignores earlier GETs", B, "tag[4:0] - seq0[4:0]", "tag[4:0]"),
    ("batch: done before the answer", B, "{bdone[27:0], 4'd0} : n", "{wl[27:0], 4'd0} : n"),
    ("batch: third line too early", B, "kl - issued[31:4] < 2", "kl - issued[31:4] < 3"),
    ("rows: sum not started afresh", R, "(cparts[rc] == 2'd0 ? 32'd0 : cacc[rc])", "cacc[rc]"),
    ("rows: done after three parts", R, "if (cparts[rc] == 2'd3) begin", "if (cparts[rc] == 2'd2) begin"),
    ("rows: a part left out", R, "| d_rdata[511:384];", ";"),
    ("rows: a new row too early", R, "(sum ? !more : !r_mine)", "(sum ? 1'b1 : !r_mine)"),
    ("rows: a word left out", R, "(r_part[95:64] + r_part[127:96])", "r_part[95:64]"),
    ("rows: queues too short", W, "q[q_t[4:0]] <= ", "q[q_t[2:0]] <= "),
    ("rows: mode kept after them", R, "cfg_sum <= mm_wdata[20];", "cfg_sum <= cfg_sum | mm_wdata[20];"),
    ("clean: reads of 8 beats", W, "c_v ? 8'd0 : 8'd7", "8'd7"),
    ("clean: write-backs not connected", W, ".m_aw(cpu_aw)", ".m_aw(1'b0)"),
    ("clean: batch request lost", W, "ar_slot && !c_v", "ar_slot"),
    ("clean: done before the last write", C, "if (owed == 0) begin", "if (1) begin"),
    ("clean: lines outside not read", C, "bit_b | {8{!s1_in}}", "bit_b"),
    ("clean: short reads counted", C, "m_ar && (m_ar_line || UPGRADE != 0);", "m_ar;"),
    ("clean: write-back not seen", C, "aw_q && inside(aw_l[25:3]) && !init", "1'b0"),
    ("clean: bits start as clear", C, "assign b_d = init;", "assign b_d = 1'b0;"),
    ("clean: done at the request", C, "- missed - back;", "- missed - send;"),
    ("clean: outside clears inside", C, "inside = on && in_window(group - region);", "inside = on;"),
    ("clean: region taken as aligned", C, "in_window(group - region);", "group[22:RW-3] == region[22:RW-3];"),
    ("clean: lines before the range", C, "s1_m <= from & upto;", "s1_m <= upto;"),
    ("clean: lines after the range", C, "s1_m <= from & upto;", "s1_m <= from;"),
    ("clean: one line of a group read", C, "s1_m <= take ? rest : hits;", "s1_m <= 8'd0;"),
    ("clean: a group's hits forgotten", C, "(hits == 0 || (take && rest == 0));", "(hits == 0 || take);"),
    # not here: a clear that wins over a set of the same line and cycle. It happens, but
    # our own read follows and takes the CPU's right to write, so it does no harm.
]
OUT = "target/tb"
os.makedirs(OUT, exist_ok=True)


def run(i, fault, seed=None, params=()):
    """One simulation; seed: of tb_walk_clean, None for tb_walker_litedram."""
    files = {W: W, B: B, C: C, R: R}
    if fault:
        _, path, old, new = fault
        text = open(path).read()
        if text.count(old) != 1:
            return "NO VERDICT: the text to change is not in " + path
        files[path] = "%s/fault%d.v" % (OUT, i)
        with open(files[path], "w") as f:
            f.write(text.replace(old, new))
    vvp = "%s/walker%d.vvp" % (OUT, i)
    if seed is None:
        top, src, args, want = "tb_walker_litedram", [files[W], files[B], files[C], files[R]], [], 4
    else:
        top, src, args, want = "tb_walk_clean", [files[C]], ["+seed=%d" % seed, "+rounds=%d" % (300 if seed % 2 else 150), "+stop"] + ["+short"] * (seed % 2), 1
    subprocess.run(["iverilog", "-g2005", "-Wno-timescale", "-s", top] + ["-Ptb_walk_clean." + p for p in params] + ["-o", vvp, "tb/%s.v" % top] + src, check=True)
    try:
        out = subprocess.run(["vvp", "-n", vvp] + args, capture_output=True, text=True, timeout=300).stdout.splitlines()
    except subprocess.TimeoutExpired:
        return "NO VERDICT: time out"
    fails = [x for x in out if x.startswith("FAIL")]
    passes = [x for x in out if x.startswith("PASS")]
    return fails[0] if fails else "\n  ".join(passes) if len(passes) == want else "NO VERDICT"


with ThreadPoolExecutor(max(1, os.cpu_count() - 2)) as ex:
    good = [ex.submit(run, 0, None)] + [ex.submit(run, 1 + s, None, s) for s in range(SEEDS)]
    upg = [ex.submit(run, 100 + s, None, s, ["HUB_UPGRADE=1"]) for s in range(SEEDS)]
    # the fault that UPGRADE is for: the hub grants writes, the module does not know
    unaware = [ex.submit(run, 120 + s, None, s, ["HUB_UPGRADE=1", "UPGRADE=0"]) for s in (1, 2)]
    found = [ex.submit(run, 1 + SEEDS + i, f, 2 if f[1] == C else None) for i, f in enumerate(FAULTS)]
good, upg, unaware, found = [[x.result() for x in part] for part in (good, upg, unaware, found)]
ok = all(x.startswith("PASS") for x in good + upg) and all(x.startswith("FAIL") for x in unaware)
print("as written:\n  " + "\n  ".join(good))
print("a hub that upgrades (NaxRiscv), UPGRADE = 1:\n  " + "\n  ".join(upg))
print("the same hub, UPGRADE = 0: " + " / ".join("caught (%s)" % x if x.startswith("FAIL") else "MISSED" for x in unaware))
for fault, result in zip(FAULTS, found):
    caught = result.startswith("FAIL")
    ok &= caught
    print("%-34s %s (%s)" % (fault[0], "caught" if caught else "MISSED", result.splitlines()[0]))
print("test-walker-board: " + ("PASS" if ok else "FAIL"))
sys.exit(not ok)
