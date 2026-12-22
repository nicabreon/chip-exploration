#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""The slowest path in an abc log, as a clock: kv-timing.py LOG SEQ.lib NAME SECONDS

Adds what the flip-flop takes, from its library: clock to output at a load of
2.88 fF and setup, both at a slew of 20 ps, the slower edge.
"""
import re
import sys

import liberty

SLEW, LOAD = 20.0, 2.88


def flipflop(path):
    """clock to output + setup of DFFHQNx1, ps"""
    c2q = setup = 0.0
    lib = liberty.parse(open(path).read()).groups[0]
    cell = [c for c in lib.sub("cell") if c.args[0].startswith("DFFHQNx1_")][0]
    for pin in cell.sub("pin"):
        for t in pin.sub("timing"):
            kind = str(t.attrs.get("timing_type"))
            for g in t.groups:
                if "index_2" not in g.attrs:
                    continue
                num = lambda k: [float(x) for x in ",".join(g.attrs[k]).split(",")]
                x, y, v = num("index_1"), num("index_2"), num("values")
                if kind == "rising_edge" and g.name in ("cell_rise", "cell_fall"):
                    c2q = max(c2q, v[x.index(SLEW) * len(y) + y.index(LOAD)])
                if kind == "setup_rising":
                    setup = max(setup, v[x.index(SLEW) * len(y) + y.index(SLEW)])
    return c2q, setup


log, seq, name, secs = sys.argv[1:]
text = re.sub(r"\x1b\[[0-9;]*m", "", open(log).read())
found = re.findall(r"Gates = *(\d+).*?Area = *([0-9.]+).*?Delay = *([0-9.]+) ps", text)
if not found:
    sys.exit(f"{name}: no delay in {log}")
gates, area, delay = found[-1]
c2q, setup = flipflop(seq)
period = float(delay) + c2q + setup
print(f"{name:20} logic {float(delay):6.0f} ps + flip-flop {c2q + setup:.0f} ps = {period:5.0f} ps"
      f"  {1000 / period:4.1f} GHz   {gates} gates  ({secs} s)")
if ends := re.findall(r"Start-point = (.*?)\.\s+End-point = (.*?)\.\s*$", text, flags=re.M):
    print(f"{'':20} from {ends[-1][0]} to {ends[-1][1]}")
