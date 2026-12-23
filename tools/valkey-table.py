#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Table of tools/valkey-share.py's raw lines. usage: valkey-table.py FILE...

Median of the repetitions, with the range of the share. All shares are of the time the
main thread worked (sleep left out). `find` is all work on the hash tables, prefetching
included; `limit` is how much faster the server could at most become without it.
"""
import re
import statistics as st
import sys

runs, order = {}, []
for f in sys.argv[1:]:
    for line in open(f):
        w = line.split()
        if w[:1] == ["D"]:
            print(f"{w[1]:8}{w[2]:6} {int(w[4]):>11,} keys {int(w[6]) / 2**20:>7,.0f} MiB")
        if w[:1] != ["R"]:
            continue
        k = tuple(w[1:6])
        if k not in runs:
            runs[k] = []
            order.append(k)
        r = {"rate": float(w[7]) / float(w[9]), "n": float(w[7])}
        if w[15] != "-":
            for name, cyc, _ in re.findall(r"(\w+)=(\d+)/(\d+)", w[15]):
                r[name] = float(cyc)
            r["busy"] = sum(v for a, v in r.items() if a not in ("rate", "n", "sleep"))
            r["all"] = r["busy"] + r["sleep"]
        runs[k].append(r)

med = lambda k, f: st.median(f(r) for r in runs[k])
print(f"\n{'':34}{'K cmd/s':>8} {'idle':>5} | {'find (range)':>16} {'limit':>6} | {'socket':>6} {'parse':>6} {'reply':>6} {'cmd':>5} {'other':>6} |"
      f" {'cycles a command':>16}   of which find | {'against plain':>13}")
for k in order:
    if k[1] == "plain":
        continue
    share = [(r["find"] + r["prefetch"]) / r["busy"] for r in runs[k]]
    f = st.median(share)
    part = lambda *n: 100 * med(k, lambda r: sum(r[x] for x in n) / r["busy"])
    plain = (k[0], "plain") + k[2:]
    against = f"{med(k, lambda r: r['rate']) / med(plain, lambda r: r['rate']):.2f}" if k[1] == "large" and plain in runs else ""
    print(f"{k[0]:8}{k[1]:6} {'uniform' if k[2] == 'u' else 'Zipf 1':8}{k[3]:4}{k[4]:5} {med(k, lambda r: r['rate']) / 1e3:8.0f} "
          f"{100 * med(k, lambda r: r['sleep'] / r['all']):4.0f}% | {100 * f:4.1f}% ({100 * min(share):4.1f}-{100 * max(share):4.1f}) {1 / (1 - f):5.2f}x |"
          f" {part('read', 'write', 'poll'):5.0f}% {part('parse'):5.0f}% {part('reply'):5.0f}% {part('command'):4.0f}% {part('other'):5.0f}% |"
          f" {med(k, lambda r: r['busy'] / r['n']):16.0f} {med(k, lambda r: (r['find'] + r['prefetch']) / r['n']):15.0f} | {against:>13}")
