#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Tables from the output of bench/sweep.c on the board (default:
# results/board-sweep.txt, times in us; -n: a console log, times in ns).
# For each point the mean time of a GET with each method, and the best
# software (the smallest of the five means) against the walker, without and
# with handing the table over. "even": GETs after each table change from which
# the walker is ahead, if a GET costs the same in a smaller batch.
# With -e FILE every checksum must be that of the host build
# (target/bench-linux/sweep.expect, tools/build-bench-linux.sh).
import argparse, re, sys
from statistics import mean

ap = argparse.ArgumentParser()
ap.add_argument("file", nargs="?", default="results/board-sweep.txt")
ap.add_argument("-n", action="store_true", help="times in ns")
ap.add_argument("-e", help="the host's output")
a = ap.parse_args()
text = re.sub(r"\n+", "\n", open(a.file, encoding="utf-8", errors="replace").read().replace("\r", ""))
want = set(l for l in open(a.e).read().split("\n") if l.startswith("SW")) if a.e else None
SOFT = ("plain", "pf2", "pf4", "pf8", "amac")
bad = len(re.findall(r"(?m)^SB", text))
for part in re.split(r"(?m)^# ==== ", text):
    points = re.findall(r"(SW .*)\n((?:SN .*\n)+)", part)
    if not points:
        continue
    print(part.split("\n", 1)[0].replace("====", "").strip())
    print("      keys      KiB nodes  GETs | us per GET: " + " ".join("%6s" % m for m in SOFT) + "   walk   hand | GETs alone  with handover  even")
    for head, body in points:
        _, group, keys, _, _, gets, size, nodes, _ = head.split()
        if want is not None and head not in want:
            bad += 1
            print("CHECKSUM NOT THE HOST'S: " + head)
        q = int(gets)
        t = {l.split()[1]: mean(map(int, l.split()[2:])) / (1000 if a.n else 1) / q for l in body.strip().split("\n")}
        soft = min(t[m] for m in SOFT)
        even = "%5.0f" % (t["hand"] * q / (soft - t["walk"])) if soft > t["walk"] else "never"
        print("%-3s %-7s %7.1f %5.2f %5d |             %s %6.2f %6.2f | %9.2fx %13.2fx %s" % (
            group, keys, int(size) / 1024, int(nodes) / q, q, " ".join("%6.2f" % t[m] for m in SOFT), t["walk"], t["hand"], soft / t["walk"], soft / (t["walk"] + t["hand"]), even))
print("%d wrong" % bad)
sys.exit(bad != 0)
