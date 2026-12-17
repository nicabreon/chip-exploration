#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Where a netlist's energy goes, by the registers its logic feeds.

  breakdown.py CELLS.json NET.json VCD GROUPS.json --cycles N --ops K

Same energy model as `tools/liberty.py energy` (switching, internal,
leakage), split by cell instead of summed:

- each toggling net charges its load: that switching energy and the
  driver's internal energy belong to the driver cell; each sink pin's
  internal energy (a flip-flop's clock pin, say) belongs to the sink cell.
  A net without a driver cell (the clock port, an input port) gives its
  switching energy to its sinks, in proportion to their pin capacitance;
- a flip-flop belongs to the group whose pattern matches the name of the net
  on its Q pin (GROUPS.json: [[regex, group], ...], first match wins);
- a clock gate belongs to the groups of the flip-flops it clocks;
- a combinational cell belongs to the groups of the flip-flops (and output
  ports, matched by name the same way) its output reaches through other
  combinational cells, split evenly between them. So a group's "logic" is
  the logic that computes what its registers will hold.

ASAP7 flip-flops have only an inverted output, and ABC absorbs the inverter
that carried the register's name. So the names come from a second netlist,
written right after dfflibmap and before abc (--names PRE.json): there a
flip-flop's output, or the inverter it drives, still bears the register's
name, and ABC leaves flip-flop cell names alone (tools/measure-breakdown.sh). Prints a table and a
JSON line with fJ per operation per group, split into registers (flip-flops
and clock gates, clock included) and logic.
"""
import argparse
import json
import os
import re
import sys
from collections import defaultdict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import liberty  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cells")
    ap.add_argument("net")
    ap.add_argument("vcd")
    ap.add_argument("groups")
    ap.add_argument("--cycles", type=int, required=True)
    ap.add_argument("--ops", type=int, required=True)
    ap.add_argument("--names", help="netlist after dfflibmap, before abc")
    a = ap.parse_args()

    lib = json.load(open(a.cells))
    top = liberty.net_top(json.load(open(a.net)))
    patterns = [(re.compile(p), g) for p, g in json.load(open(a.groups))]

    def group_of(name):
        for rx, g in patterns:
            if rx.search(name):
                return g
        return None

    # Names of every bit: public names first, then yosys' own.
    names = defaultdict(list)
    for n, nn in sorted(top["netnames"].items(), key=lambda kv: kv[1].get("hide_name", 0)):
        for bit in nn["bits"]:
            if isinstance(bit, int):
                names[bit].append(n)

    def bit_group(bit):
        for n in names.get(bit, []):
            g = group_of(n.lstrip("\\"))
            if g:
                return g
        return None

    driver, sinks = {}, defaultdict(list)
    for cn, c in top["cells"].items():
        pins = lib[c["type"]]["pins"]
        for pin, bits in c["connections"].items():
            for bit in bits:
                if not isinstance(bit, int):
                    continue
                if pins[pin]["dir"] == "output":
                    driver[bit] = (cn, pin)
                else:
                    sinks[bit].append((cn, pin))

    def outputs(cn):
        c = top["cells"][cn]
        pins = lib[c["type"]]["pins"]
        return [b for p, bits in c["connections"].items() if pins[p]["dir"] == "output"
                for b in bits if isinstance(b, int)]

    kind = {}
    for cn, c in top["cells"].items():
        L = lib[c["type"]]
        kind[cn] = "ff" if L["ff"] else "icg" if L.get("icg") else "comb"

    port_bits = {}
    for pn, p in top["ports"].items():
        if p["direction"] == "output":
            for b in p["bits"]:
                if isinstance(b, int):
                    port_bits[b] = group_of(pn) or f"port {pn}"

    # Register names from the netlist before abc: the names on a flip-flop's
    # output bits and on the outputs of the inverters or buffers it drives.
    pre_names = {}
    if a.names:
        pre = liberty.net_top(json.load(open(a.names)))
        pnames = defaultdict(list)
        for n, nn in sorted(pre["netnames"].items(), key=lambda kv: kv[1].get("hide_name", 0)):
            for bit in nn["bits"]:
                if isinstance(bit, int):
                    pnames[bit].append(n)
        psinks = defaultdict(list)
        for cn, c in pre["cells"].items():
            if c["type"] in ("$_NOT_", "$_BUF_"):
                psinks[c["connections"]["A"][0]].append(c["connections"]["Y"][0])
        for cn, c in pre["cells"].items():
            L = lib.get(c["type"])
            if not L or not L["ff"]:
                continue
            outs = [b for p, bits in c["connections"].items() if L["pins"][p]["dir"] == "output"
                    for b in bits if isinstance(b, int)]
            ns = [n for b in outs for n in pnames.get(b, [])]
            ns += [n for b in outs for y in psinks.get(b, []) for n in pnames.get(y, [])]
            pre_names[cn] = ns

    # Group shares of every cell.
    share = {}
    unnamed = 0
    for cn in top["cells"]:
        if kind[cn] == "ff":
            gs = [bit_group(b) for b in outputs(cn)]
            gs += [group_of(n.lstrip("\\")) for n in pre_names.get(cn, [])]
            g = next((x for x in gs if x), None)
            if g is None:
                unnamed += 1
                g = "unnamed registers"
            share[cn] = {g: 1.0}

    def comb_share(cn, stack):
        if cn in share:
            return share[cn]
        if cn in stack:
            return {}
        stack.add(cn)
        acc = defaultdict(float)
        for b in outputs(cn):
            if b in port_bits:
                acc[port_bits[b]] += 1.0
            for sc, _ in sinks[b]:
                if kind[sc] == "ff":
                    for g in share[sc]:
                        acc[g] += 1.0
                elif kind[sc] == "comb":
                    for g in comb_share(sc, stack):
                        acc[g] += 1.0
                else:
                    for g in icg_share(sc, stack):
                        acc[g] += 1.0
        stack.discard(cn)
        gs = list(acc)
        res = {g: 1.0 / len(gs) for g in gs} if gs else {"(drives nothing)": 1.0}
        share[cn] = res
        return res

    def icg_share(cn, stack):
        if cn in share:
            return share[cn]
        acc = defaultdict(float)
        for b in outputs(cn):
            for sc, _ in sinks[b]:
                if kind[sc] == "ff":
                    for g, w in share[sc].items():
                        acc[g] += w
        tot = sum(acc.values()) or 1.0
        res = {g: w / tot for g, w in acc.items()} or {"(drives nothing)": 1.0}
        share[cn] = res
        return res

    sys.setrecursionlimit(100000)
    for cn in top["cells"]:
        if kind[cn] == "icg":
            icg_share(cn, set())
    for cn in top["cells"]:
        if kind[cn] == "comb":
            comb_share(cn, set())

    # Energy per cell.
    toggles = liberty.vcd_toggles(a.vcd)
    bit_toggles = {}
    for name, nn in top["netnames"].items():
        tg = toggles.get(name.lstrip("\\"))
        if tg is None:
            continue
        for k, bit in enumerate(nn["bits"]):
            if isinstance(bit, int) and k < len(tg):
                bit_toggles.setdefault(bit, tg[k])

    cell_e = defaultdict(float)
    missing = 0
    total = 0.0
    for bit in set(sinks) | set(driver):
        t = bit_toggles.get(bit)
        if t is None:
            missing += 1
            continue
        if t == 0:
            continue
        caps = [lib[top["cells"][sc]["type"]]["pins"][p]["cap"] + liberty.WIRE_FF for sc, p in sinks[bit]]
        load = sum(caps)
        e_sw = t * 0.5 * load * liberty.VDD ** 2
        total += e_sw
        if bit in driver:
            cn, p = driver[bit]
            e = e_sw + t * liberty.pin_energy(lib[top["cells"][cn]["type"]]["pins"][p], load)
            cell_e[cn] += e
            total += e - e_sw
        elif load > 0:
            for (sc, _), cap in zip(sinks[bit], caps):
                cell_e[sc] += e_sw * cap / load
        for sc, p in sinks[bit]:
            e = t * liberty.pin_energy(lib[top["cells"][sc]["type"]]["pins"][p], load)
            cell_e[sc] += e
            total += e
    leak_fj = 1e-12 * a.cycles * liberty.CYCLE_PS * 1e-12 / 1e-15
    for cn, c in top["cells"].items():
        e = lib[c["type"]]["leak_pw"] * leak_fj
        cell_e[cn] += e
        total += e

    per = a.cycles * a.ops
    regs, logic, area, nff = defaultdict(float), defaultdict(float), defaultdict(float), defaultdict(float)
    for cn, c in top["cells"].items():
        for g, w in share[cn].items():
            (logic if kind[cn] == "comb" else regs)[g] += w * cell_e[cn] / per
            area[g] += w * lib[c["type"]]["area"]
            if kind[cn] == "ff":
                nff[g] += w
    gs = sorted(set(regs) | set(logic), key=lambda g: -(regs[g] + logic[g]))
    tot = sum(regs.values()) + sum(logic.values())
    print(f"total {tot:.1f} fJ per op (liberty model {total / per:.1f}); "
          f"{unnamed} flip-flops without a group; {missing} nets not in the VCD")
    print("| Group | registers fJ | logic fJ | total fJ | share | flip-flops | area um2 |")
    print("| --- | --- | --- | --- | --- | --- | --- |")
    for g in gs:
        e = regs[g] + logic[g]
        print(f"| {g} | {regs[g]:.1f} | {logic[g]:.1f} | {e:.1f} | {100 * e / tot:.1f}% "
              f"| {nff[g]:.0f} | {area[g]:.1f} |")
    print(json.dumps({"total_fj": round(tot, 2),
                      "groups": {g: {"registers_fj": round(regs[g], 2), "logic_fj": round(logic[g], 2),
                                     "flip_flops": round(nff[g]), "area_um2": round(area[g], 2)}
                                 for g in gs}}))


if __name__ == "__main__":
    main()
