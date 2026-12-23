#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Tables from the output of bench/kvstore.c on the board (default:
# results/board-kv.txt; runs begin with a line "# ==== name").
# For each size and mix the mean time of an operation, in us: the best
# software method (smallest mean), S1 (walk, GETs alone, without its handover)
# and S2 (the faster of kv and kvpf); then S2 against the best software, and the
# largest spread between repetitions of the two. After them the loading of the
# table by PUTs, S1's handover, S2's start and the nodes S2 forgot.
# With -e FILE every checksum must be that of the host build
# (target/bench-linux/kvstore.expect, tools/build-bench-linux.sh).
import argparse, re, sys
from statistics import mean

ap = argparse.ArgumentParser()
ap.add_argument("file", nargs="?", default="results/board-kv.txt")
ap.add_argument("-e", help="the host's output")
a = ap.parse_args()
text = re.sub(r"\n+", "\n", open(a.file, encoding="utf-8", errors="replace").read().replace("\r", ""))
want = set(l for l in open(a.e).read().split("\n") if l.startswith("SW")) if a.e else None
bad = len(re.findall(r"(?m)^SB", text))
KV, points = ("kv", "kvpf"), 0
for part in re.split(r"(?m)^# ==== ", text):
    if "\nSW " not in part:
        continue
    print("== " + part.split("\n", 1)[0].replace("====", "").strip())
    print("mix keys       MiB | plain   pf4 amac8 amac16 |   S1 |   S2 | S2 over the best software   spread")
    for head, body in re.findall(r"(SW .*)\n((?:SN .*\n)*)", part):
        points += 1
        if want is not None and head not in want:
            bad += 1
            print("CHECKSUM NOT THE HOST'S: " + head)
        _, mix, keys, _, _, q, size, _, _ = head.split()
        t = {l.split()[1]: [int(x) / 1000 / int(q) for x in l.split()[2:]] for l in body.strip().split("\n") if l}
        soft = [m for m in t if m not in KV + ("walk",) and all(t[m])]
        if not soft:
            continue                       # S2 alone (-s)
        best = min(soft, key=lambda m: mean(t[m]))
        kv = min(KV, key=lambda m: mean(t[m]))
        spread = max(max(t[m]) / min(t[m]) for m in (best, kv)) - 1
        print("%s  %-7s %6.0f | %s | %s | %.3f | %5.1fx (%s, %s)  %.1f%%" % (
            mix, keys, int(size) / 2**20, " ".join("%5.2f" % mean(t[m]) for m in ("plain", "pf4", "amac8", "amac16")),
            "%.2f" % mean(t["walk"]) if "walk" in t else "   -", mean(t[kv]), mean(t[best]) / mean(t[kv]), best, kv, 100 * spread))
    for k in dict.fromkeys(re.findall(r"(?m)^SL (\d+)", part)):
        load = {}
        for m, n, ns in re.findall(r"(?m)^SL %s (\w+) (\d+) (\d+)" % k, part):
            load.setdefault(m, []).append(int(ns) / 1000 / int(n))
        load = {m: mean(v) for m, v in load.items()}
        soft = {m: v for m, v in load.items() if m not in KV}
        s2 = min(load[m] for m in KV if m in load)
        sec = lambda c: ", ".join("%.2f" % (int(x) / 1e9) for x in re.findall(r"(?m)^%s %s (\d+)" % (c, k), part))
        print("load 2^%d keys, us a PUT: %s; S2 %.3f%s" % (
            int(k).bit_length() - 1, " ".join("%s %.2f" % x for x in soft.items()), s2, " (%.1fx)" % (min(soft.values()) / s2) if soft else ""))
        print("  S1's handover %s s; S2's start %s s; nodes forgotten %s" % (
            sec("SH") or "-", sec("SE"), ", ".join(re.findall(r"(?m)^SK %s forgotten (\d+)" % k, part))))
print("%d points, %d wrong" % (points, bad))
sys.exit(bad != 0 or points == 0)
