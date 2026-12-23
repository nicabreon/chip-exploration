#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Simulates the board's S2 walker (rtl/board/kv_litedram.v with
# rtl/ref/kv_walker.v) in tb/tb_kv_litedram.v: random GETs, PUTs and DELETEs,
# one by one and in batches, against a plain key-value store, with models of
# LiteDRAM's eight ports and of the AXI memory of the lists; 8, 16 and 32
# contexts, 4 and 8 lines of the lists in flight, short and long bank queues, few and many buckets, a table that
# fills up. Then plants one fault at a time in the RTL and requires that the
# testbench notices each. All runs at once, under half a minute.
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
B, K = "rtl/board/kv_litedram.v", "rtl/ref/kv_walker.v"
C16, C32, SMALL, FULL = ["C=16", "CW=4"], ["C=32", "CW=5", "NLW=3"], ["QA=1"], ["FS=4", "FSW=2"]
GOOD = [("seed %d" % s, [], s) for s in range(1, 7)] + [
    ("16 contexts", C16, 7), ("16 contexts, 8 buckets", C16 + ["NB=8", "KEYS=60"], 8),
    ("queues of 2", SMALL, 9), ("queues of 2, 16 contexts", SMALL + C16, 10),
    ("4 buckets", ["NB=4", "KEYS=48"], 11), ("full table", FULL, 12),
    ("16 contexts, 8 lines", C16 + ["NLW=3"], 13), ("32 contexts", C32, 14), ("32 contexts, 8 buckets", C32 + ["NB=8", "KEYS=60"], 15),
    ("queues of 2, 32 contexts", SMALL + C32, 16), ("32 contexts, full table", C32 + FULL, 17)]
FAULTS = [   # name, file, text, its replacement, parameters
    ("bridge: a full bank queue takes more", B, "assign room[g] = !q_n[QA] && !w_n[QA];", "assign room[g] = 1'b1;", SMALL + C16),
    ("bridge: write data late", B, "assign wdata_valid[g] = w_h != w_t;", "reg [5:0] late; always @(posedge clk) late <= {late, w_h != w_t}; assign wdata_valid[g] = late[5] && w_h != w_t;", []),
    ("bridge: the whole beat written", B, "wire [15:0]  b_mask = {{4{w_mask[3]}}, {4{w_mask[2]}}, {4{w_mask[1]}}, {4{w_mask[0]}}};", "wire [15:0]  b_mask = 16'hffff;", []),
    ("bridge: data of the first beat", B, "d_wdata[d_beat * 128 +: 128]", "d_wdata[0 +: 128]", []),
    ("bridge: wrong slot in the line", B, "<< (bt[1:0] * 128)", "<< (0 * 128)", []),
    ("bridge: write data not taken away", B, "if (wdata_ready[g]) w_h <= w_h + 1'b1;", "if (wdata_ready[g] && !push) w_h <= w_h + 1'b1;", []),
    ("bridge: command lost under stall", B, "wire            pop = q_h != q_t && (!v || cmd_ready[g]);", "wire            pop = q_h != q_t;", []),
    ("bridge: a write tagged as a read", B, "wire [7:0]   issue = cmd_valid & cmd_ready & ~cmd_we;", "wire [7:0]   issue = cmd_valid & cmd_ready;", []),
    ("lists: line lost beside an answer", B, "wire         l_send = l_full != 0 && back == 0;", "wire         l_send = l_full != 0;", []),
    ("lists: request lost", B, "wire         ar_room = !ar_valid || ar_ready;", "wire         ar_room = 1'b1;", []),
    ("lists: line sent a beat early", B, "if (l_n[r_id] == 3'd7) l_full", "if (l_n[r_id] == 3'd6) l_full", []),
    ("results: counted when sent", B, ".d_posted(b_valid)", ".d_posted(w_valid && w_ready && w_last)", []),
    ("results: whole lines written", B, "assign w_strb = {{4{w_m[1]}}, {4{w_m[0]}}};", "assign w_strb = 8'hff;", []),
    ("results: a line over the last one", B, "wire         w_room = !aw_valid && !w_on;", "wire         w_room = !aw_valid;", []),
    ("sets: the next batch starts too soon", K, "wire        g_go = !b_busy &&", "wire        g_go = !b_on &&", []),
    ("sets: results counted to set 0", K, "done[b_set] <= b_n - done[b_set] >= 16 ? done[b_set] + 32'd16 : b_n;", "done[0] <= b_n - done[0] >= 16 ? done[0] + 32'd16 : b_n;", []),
    ("sets: a waiting batch forgotten", K, "s_wait[g_set] <= mm_wdata != 0;", "s_wait[g_set] <= 1'b0;", []),
    ("walker: beat of the line not given", K, "d_beat <= x_addr[5:4];", "d_beat <= 2'd0;", []),
    ("walker: same bucket at once", K, "(s_wr || ctyp[k] != GET)) s_clash = 1'b1;", "(s_wr || ctyp[k] != GET)) s_clash = 1'b0;", C16 + ["NB=4", "KEYS=48"]),
    ("walker: second request of a row lost", K, "wire          o_pop = oq_any && o_go && h_v == o_pick;", "wire          o_pop = oq_any && o_go;", C16),
    ("walker: a full table inserts", K, "wire          a_full = !fs_any && next_new >= cfg_limit;", "wire          a_full = 1'b0;", FULL),
    ("walker: a full stack takes more", K, "if (fs_n == FS) forgotten", "if (1'b0) forgotten", FULL),
    ("bridge: slots of 32 at most", B, "localparam IW = C + NL > 32 ? 6 : 5;", "localparam IW = 5;", C32),
    ("lists: 4 lines at most", B, "ar_id <= l_slot[NLW-1:0];", "ar_id <= l_slot[1:0];", C32),
    ("walker: hash without its second xor", K, "hb2 = y ^ (y >> 11);", "hb2 = y;", []),
]
OUT = "target/tb"
os.makedirs(OUT, exist_ok=True)


def run(i, params, seed, fault=None):
    files = {B: B, K: K}
    if fault:
        _, path, old, new, _ = fault
        text = open(path).read()
        if text.count(old) != 1:
            return "NO VERDICT: the text to change is not in " + path
        files[path] = "%s/kvfault%d.v" % (OUT, i)
        with open(files[path], "w") as f:
            f.write(text.replace(old, new))
    vvp = "%s/kvboard%d.vvp" % (OUT, i)
    subprocess.run(["iverilog", "-g2005", "-Wno-timescale", "-s", "tb_kv_litedram"] + ["-Ptb_kv_litedram." + p for p in params] +
                   ["-o", vvp, "tb/tb_kv_litedram.v", files[B], files[K]], check=True)
    try:
        out = subprocess.run(["vvp", "-n", vvp, "+seed=%d" % seed], capture_output=True, text=True, timeout=200).stdout.splitlines()
    except subprocess.TimeoutExpired:
        return "NO VERDICT: time out"
    os.remove(vvp)
    for j, x in enumerate(out):
        if x.startswith("PASS"):
            return x
        if x.startswith("FAIL"):
            return "FAIL: " + (out[j - 1] if j else x)
        if x.startswith("kv_walker:"):
            return "FAIL: " + x
    return "NO VERDICT"


with ThreadPoolExecutor(max(1, os.cpu_count() - 2)) as ex:
    good = [ex.submit(run, i, p, s) for i, (_, p, s) in enumerate(GOOD)]
    found = [ex.submit(run, len(GOOD) + i, f[4], 2, f) for i, f in enumerate(FAULTS)]
good, found = [x.result() for x in good], [x.result() for x in found]
ok = all(x.startswith("PASS") for x in good)
for (name, _, _), x in zip(GOOD, good):
    print("%-26s %s" % (name, x))
for fault, x in zip(FAULTS, found):
    caught = x.startswith("FAIL")
    ok &= caught
    print("%-40s %s (%s)" % (fault[0], "caught" if caught else "MISSED", x))
print("test-kv-board: " + ("PASS" if ok else "FAIL"))
sys.exit(not ok)
