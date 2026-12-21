#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""First-order dynamic energy of a gate-level netlist from Liberty data.

Subcommands:
  extract OUT.json LIB...          parse Liberty files into a compact cell table
  models  CELLS.json NET.json OUT.v
                                   write Verilog simulation models for the
                                   cells a yosys netlist uses (from the
                                   Liberty 'function' and 'ff' groups)
  energy  CELLS.json NET.json VCD --cycles N --ops K [--port NAME ...]
                                   energy per operation from the toggles in a
                                   VCD of the netlist's top-level nets

Energy model (what a power tool does in averaged mode, without parasitics):
  switching  each toggle of a net charges or discharges its load:
             0.5 * C * VDD^2, C = sum of the sink pin capacitances plus an
             assumed local wire of WIRE_FF per sink
  internal   each toggle of a cell output costs the cell's internal energy
             for that pin (Liberty internal_power, looked up at an input
             slew of SLEW_PS and the net's load, rise and fall averaged,
             summed over the power and ground pins); each toggle of an input
             pin with its own internal_power (a flip-flop clock) costs that
  leakage    the cell's state-independent leakage times the cycle time

Clock energy (clock_pins_fj) covers the clk net, the gated clocks out of
integrated clock gates and the gates' own internal energy.

Not modelled: glitches (the simulation has zero delay), the clock tree, wire
parasitics beyond WIRE_FF, and the 'when' conditions of internal power.
Liberty units assumed: capacitance fF, voltage V, so energy is fJ; leakage pW.
"""
import json
import re
import sys
from collections import defaultdict

import os

VDD = 0.7          # V, ASAP7 typical corner (voltage_map in the libraries)
SLEW_PS = float(os.environ.get("SLEW_PS", 20.0))  # input slew for look-ups (assumed)
WIRE_FF = float(os.environ.get("WIRE_FF", 0.2))   # local wire per sink, fF (assumed: about 1 um at 0.2 fF/um)
CYCLE_PS = 1000.0  # 1 GHz

# --- Liberty parser -------------------------------------------------------

TOKEN = re.compile(r'"(?:[^"\\]|\\.)*"|[^\s(){}:;,"]+|[(){}:;,]')


class Group:
    __slots__ = ("name", "args", "attrs", "groups")

    def __init__(self, name, args):
        self.name, self.args = name, args
        self.attrs, self.groups = {}, []

    def sub(self, name):
        return [g for g in self.groups if g.name == name]


def unquote(s):
    return s[1:-1] if s.startswith('"') else s


def parse(text):
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S).replace("\\\n", " ")
    toks = TOKEN.findall(text)
    pos = 0

    def stmts(group):
        nonlocal pos
        while pos < len(toks) and toks[pos] != "}":
            name = toks[pos]
            pos += 1
            if toks[pos] == ":":
                # A simple attribute's value is one token; the ';' is
                # sometimes left out at the end of the line.
                group.attrs[name] = unquote(toks[pos + 1])
                pos += 2
                if toks[pos] == ";":
                    pos += 1
            elif toks[pos] == "(":
                pos += 1
                args = []
                while toks[pos] != ")":
                    if toks[pos] != ",":
                        args.append(unquote(toks[pos]))
                    pos += 1
                pos += 1
                if pos < len(toks) and toks[pos] == "{":
                    pos += 1
                    g = Group(name, args)
                    stmts(g)
                    pos += 1
                    group.groups.append(g)
                else:
                    if pos < len(toks) and toks[pos] == ";":
                        pos += 1
                    group.attrs[name] = args
            else:
                pos += 1

    root = Group("root", [])
    stmts(root)
    return root


def numbers(s):
    if isinstance(s, list):
        s = ",".join(s)
    return [float(x) for x in re.split(r"[,\s]+", s.strip()) if x]


def table(g):
    """A power table as (index_1, index_2, rows); scalar tables have no index."""
    vals = g.attrs.get("values")
    rows = [numbers(v) for v in (vals if isinstance(vals, list) else [vals])]
    i1 = numbers(g.attrs["index_1"]) if "index_1" in g.attrs else None
    i2 = numbers(g.attrs["index_2"]) if "index_2" in g.attrs else None
    return {"i1": i1, "i2": i2, "rows": rows}


def extract(out, libs):
    cells = {}
    for path in libs:
        lib = parse(open(path).read()).groups[0]
        for c in lib.sub("cell"):
            name = c.args[0]
            leak = 0.0
            for lp in c.sub("leakage_power"):
                if "when" not in lp.attrs and lp.attrs.get("related_pg_pin") == "VDD":
                    leak = float(lp.attrs["value"])
            pins = {}
            for p in c.sub("pin"):
                power = []
                for ip in p.sub("internal_power"):
                    entry = {"pg": ip.attrs.get("related_pg_pin", ""),
                             "related": ip.attrs.get("related_pin", "")}
                    for kind in ("rise_power", "fall_power"):
                        t = ip.sub(kind)
                        if t:
                            entry[kind] = table(t[0])
                    power.append(entry)
                roles = [k for k, v in p.attrs.items()
                         if k.startswith("clock_gate_") and v == "true"]
                pins[p.args[0]] = {
                    "dir": p.attrs.get("direction", ""),
                    "cap": float(p.attrs.get("capacitance", 0.0)),
                    "function": p.attrs.get("function"),
                    "power": power,
                    "cg_role": roles[0] if roles else None,
                }
            ffs = [{"state": f.args[0], "inv": f.args[1] if len(f.args) > 1 else None,
                    "clock": f.attrs.get("clocked_on"), "next": f.attrs.get("next_state")}
                   for f in c.sub("ff")]
            cells[name] = {"area": float(c.attrs.get("area", 0.0)), "leak_pw": leak,
                           "pins": pins, "ff": ffs, "latch": bool(c.sub("latch")),
                           "icg": c.attrs.get("clock_gating_integrated_cell")}
    json.dump(cells, open(out, "w"))
    print(f"{len(cells)} cells")


# --- Verilog models -------------------------------------------------------

def vexpr(f):
    """Liberty boolean function to a Verilog expression."""
    toks = re.findall(r"[A-Za-z_][A-Za-z0-9_]*|[01]|[!*+^&|()']", f)
    out, prev_operand = [], False
    for t in toks:
        operand_start = t not in ("*", "+", "^", "&", "|", ")", "'")
        if prev_operand and operand_start:
            out.append("&")  # Liberty: juxtaposition means AND
        if t == "'":
            out.append("^1'b1")
            prev_operand = True
            continue
        out.append({"!": "~", "*": "&", "+": "|", "1": "1'b1", "0": "1'b0"}.get(t, t))
        prev_operand = t not in ("!", "*", "+", "^", "&", "|", "(")
    return " ".join(out)


def used_cells(net):
    top = net_top(net)
    return sorted({c["type"] for c in top["cells"].values()})


def net_top(net):
    mods = net["modules"]
    tops = [m for m in mods.values() if m.get("attributes", {}).get("top")]
    return tops[0] if tops else next(iter(mods.values()))


def models(cells_json, net_json, out):
    cells = json.load(open(cells_json))
    net = json.load(open(net_json))
    lines = ["// Generated by tools/liberty.py from the Liberty function and ff groups.",
             "`timescale 1ns / 1ps"]
    for name in used_cells(net):
        if name not in cells:
            continue   # a black box (an SRAM): its Verilog comes from elsewhere
        c = cells[name]
        pins = c["pins"]
        ports = [p for p in pins if pins[p]["dir"] in ("input", "output")]
        lines.append(f"module {name} ({', '.join(ports)});")
        for p in ports:
            lines.append(f"  {pins[p]['dir']} {p};")
        if c.get("icg"):
            lines += icg_model(name, c)
            continue
        if c["latch"]:
            sys.exit(f"{name}: latches are not modelled")
        for i, ff in enumerate(c["ff"]):
            lines.append(f"  reg {ff['state']} = 1'b0;")
            if ff["inv"]:
                lines.append(f"  wire {ff['inv']} = ~{ff['state']};")
            lines.append(f"  wire ck{i} = {vexpr(ff['clock'])};")
            lines.append(f"  always @(posedge ck{i}) {ff['state']} <= {vexpr(ff['next'])};")
        for p in ports:
            if pins[p]["dir"] == "output" and pins[p]["function"]:
                lines.append(f"  assign {p} = {vexpr(pins[p]['function'])};")
        lines.append("endmodule")
    open(out, "w").write("\n".join(lines) + "\n")


def icg_model(name, c):
    """An integrated clock gate of the latch_posedge(_precontrol) kind: a latch
    open while the clock is low holds enable | test enable, and the gated clock
    is the clock AND the latch."""
    if not c["icg"].startswith("latch_posedge"):
        sys.exit(f"{name}: clock gate kind {c['icg']} is not modelled")
    role = {p["cg_role"]: n for n, p in c["pins"].items() if p["cg_role"]}
    clk, en, out = role["clock_gate_clock_pin"], role["clock_gate_enable_pin"], role["clock_gate_out_pin"]
    test = role.get("clock_gate_test_pin")
    return ["  reg IQ = 1'b0;",
            f"  always @* if (!{clk}) IQ = {en}{' | ' + test if test else ''};",
            f"  assign {out} = {clk} & IQ;",
            "endmodule"]


# --- Energy ---------------------------------------------------------------

def interp(x, xs, ys):
    if len(xs) == 1:
        return ys[0]
    if x <= xs[0]:
        i = 0
    elif x >= xs[-1]:
        i = len(xs) - 2
    else:
        i = max(k for k in range(len(xs) - 1) if xs[k] <= x)
    t = (x - xs[i]) / (xs[i + 1] - xs[i])
    return ys[i] + t * (ys[i + 1] - ys[i])


def lookup(t, slew, load):
    rows = t["rows"]
    if t["i1"] is None:
        return rows[0][0]
    if t["i2"] is None:
        flat = rows[0] if len(rows) == 1 else [r[0] for r in rows]
        return interp(slew, t["i1"], flat)
    col = [interp(load, t["i2"], r) for r in rows]
    return interp(slew, t["i1"], col)


def pin_energy(pin, load):
    """Internal energy per toggle of a pin: average of rise and fall, averaged
    over the related pins and conditions, summed over power and ground pins."""
    per_pg = defaultdict(list)
    for e in pin["power"]:
        vals = [lookup(e[k], SLEW_PS, load) for k in ("rise_power", "fall_power") if k in e]
        if vals:
            per_pg[e["pg"]].append(sum(vals) / len(vals))
    return sum(sum(v) / len(v) for v in per_pg.values())


def vcd_toggles(path):
    """Toggles per bit, by normalised net name: {name: [toggles of bit k]}."""
    ids, last, counts = {}, {}, {}
    in_defs, dumping_init = True, False
    for line in open(path):
        s = line.strip()
        if not s:
            continue
        if in_defs:
            if s.startswith("$var"):
                f = s.split()
                width, code, name = int(f[2]), f[3], f[4].lstrip("\\")
                ids.setdefault(code, []).append(name)
                counts[name] = [0] * width
                last[code] = None
            elif s.startswith("$enddefinitions"):
                in_defs = False
            continue
        if s.startswith("$dumpvars"):
            dumping_init = True
            continue
        if s.startswith("$dumpoff"):
            break      # the end of a window (tb/tb_rv32_dram.v)
        if s.startswith("$end"):
            dumping_init = False
            continue
        if s[0] == "#" or s[0] == "$":
            continue
        if s[0] in "bB":
            val, code = s[1:].split()
        elif s[0] in "rR":
            continue
        else:
            val, code = s[0], s[1:]
        names = ids.get(code)
        if not names:
            continue
        width = len(counts[names[0]])
        val = val.rjust(width, "0" if val[0] in "01" else val[0])
        prev = last[code]
        last[code] = val
        if prev is None or dumping_init:
            continue
        for k in range(width):
            a, b = prev[width - 1 - k], val[width - 1 - k]
            if a != b and a in "01" and b in "01":
                for n in names:
                    counts[n][k] += 1
    return counts


def energy(cells_json, net_json, vcd, cycles, ops, ports):
    cells = json.load(open(cells_json))
    top = net_top(json.load(open(net_json)))
    toggles = vcd_toggles(vcd)

    bit_toggles = {}
    for name, nn in top["netnames"].items():
        tg = toggles.get(name.lstrip("\\"))
        if tg is None:
            continue
        for k, bit in enumerate(nn["bits"]):
            if isinstance(bit, int) and k < len(tg):
                bit_toggles.setdefault(bit, tg[k])

    sinks, driver = defaultdict(list), {}
    area = leak = 0.0
    # black boxes (SRAMs) are priced elsewhere, per access; only the nets
    # around them count here
    blackboxes = [c for c in top["cells"].values() if c["type"] not in cells]
    lcells = [c for c in top["cells"].values() if c["type"] in cells]
    for c in lcells:
        lib = cells[c["type"]]
        area += lib["area"]
        leak += lib["leak_pw"]
        for pin, bits in c["connections"].items():
            for bit in bits:
                if not isinstance(bit, int):
                    continue
                if lib["pins"][pin]["dir"] == "output":
                    driver[bit] = (c["type"], pin)
                else:
                    sinks[bit].append((c["type"], pin))

    # The clock: the clk port and the gated clocks out of clock gates. The
    # clock gates' own internal energy counts as clock energy too.
    clock_bits = {b for n, nn in top["netnames"].items() if n == "clk" for b in nn["bits"]}
    clock_bits |= {b for b, (ct, _) in driver.items() if cells[ct].get("icg")}
    e_sw = e_int = e_clock = e_ff = e_icg = 0.0
    clk_port = {b for n, nn in top["netnames"].items() if n == "clk" for b in nn["bits"]}
    ungated = sum(1 for c in lcells if cells[c["type"]]["ff"]
                  and any(b in clk_port
                          for b in c["connections"].get(cells[c["type"]]["ff"][0]["clock"], [])))
    missing = 0
    for bit in set(sinks) | set(driver):
        t = bit_toggles.get(bit)
        if t is None:
            missing += 1
            continue
        if t == 0:
            continue
        load = sum(cells[ct]["pins"][p]["cap"] + WIRE_FF for ct, p in sinks[bit])
        e = t * 0.5 * load * VDD * VDD
        e_sw += e
        for ct, p in sinks[bit]:
            e_pin = t * pin_energy(cells[ct]["pins"][p], load)
            e_int += e_pin
            if bit in clock_bits:
                e += e_pin
                if cells[ct].get("icg"):
                    e_icg += e_pin
            elif cells[ct]["ff"]:
                e_ff += e_pin
        if bit in driver:
            ct, p = driver[bit]
            e_pin = t * pin_energy(cells[ct]["pins"][p], load)
            e_int += e_pin
            if cells[ct].get("icg"):
                e_clock += e_pin
                e_icg += e_pin
            elif cells[ct]["ff"]:
                e_ff += e_pin
        if bit in clock_bits:
            e_clock += e
    e_leak = leak * 1e-12 * cycles * CYCLE_PS * 1e-12 / 1e-15

    total = e_sw + e_int + e_leak
    res = {
        "cells": len(lcells), "area_um2": round(area, 2),
        "cycles": cycles, "ops_per_cycle": ops,
        "fj_per_op": round(total / cycles / ops, 2),
        "switching_fj": round(e_sw / cycles / ops, 2),
        "internal_fj": round(e_int / cycles / ops, 2),
        "leakage_fj": round(e_leak / cycles / ops, 4),
        "clock_pins_fj": round(e_clock / cycles / ops, 2),
        # clock pins plus the flip-flops' own D and Q internal energy; the
        # rest is the logic between the registers and the nets it drives
        "registers_fj": round((e_clock + e_ff) / cycles / ops, 2),
        "flip_flops": sum(1 for c in lcells if cells[c["type"]]["ff"]),
        "clock_gates": sum(1 for c in lcells if cells[c["type"]].get("icg")),
        # internal energy of the clock gates themselves (part of clock_pins_fj)
        "clock_gates_fj": round(e_icg / cycles / ops, 2),
        # flip-flops clocked straight from clk, not through a clock gate
        "ungated_flip_flops": ungated,
        "nets_without_toggles": missing,
    }
    if blackboxes:
        res["black_boxes"] = len(blackboxes)
    for p in ports:
        tg = toggles.get(p)
        if tg is None:
            sys.exit(f"port {p} not in the VCD")
        res[f"{p}_toggles_per_op"] = round(sum(tg) / cycles / ops, 2)
    print(json.dumps(res))


def summary(path, wire_ff_per_um, lengths_um):
    """Hop energy (router + wire of each length) against each operation."""
    res = {}
    for line in open(path):
        name, js = line.split(" ", 1)
        res[name] = json.loads(js)
    hop = res.pop("router5")
    bits = hop["out_flat_toggles_per_op"]
    print(f"router logic per hop: {hop['fj_per_op']} fJ, of which clock pins "
          f"{hop['clock_pins_fj']} fJ; {bits} wire bits toggle per hop")
    print(f"wire: {wire_ff_per_um} fF/um, VDD {VDD} V, "
          f"{round(bits * 0.5 * wire_ff_per_um * VDD * VDD, 3)} fJ per um per hop")
    ops = list(res)
    print("| Hop wire (um) | Wire fJ | Hop fJ | " + " | ".join(f"Hop / {o}" for o in ops) + " |")
    print("| --- " * (3 + len(ops)) + "|")
    for L in lengths_um:
        wire = bits * 0.5 * wire_ff_per_um * L * VDD * VDD
        total = hop["fj_per_op"] + wire
        ratios = " | ".join(f"{total / res[o]['fj_per_op']:.2f}" for o in ops)
        print(f"| {L} | {wire:.0f} | {total:.0f} | {ratios} |")
    print("| Design | fJ per op | registers fJ | of which clock pins fJ | cells | area um2 |")
    print("| --- | --- | --- | --- | --- | --- |")
    for o, r in [("router5 (per hop)", hop)] + [(o, res[o]) for o in ops]:
        print(f"| {o} | {r['fj_per_op']} | {r['registers_fj']} | {r['clock_pins_fj']} "
              f"| {r['cells']} | {r['area_um2']} |")


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "summary":
        summary(args[0], float(args[1]), [int(x) for x in args[2:]])
    elif cmd == "extract":
        extract(args[0], args[1:])
    elif cmd == "models":
        models(*args)
    elif cmd == "energy":
        import argparse
        ap = argparse.ArgumentParser(prog="liberty.py energy")
        ap.add_argument("cells")
        ap.add_argument("net")
        ap.add_argument("vcd")
        ap.add_argument("--cycles", type=int, required=True)
        ap.add_argument("--ops", type=int, required=True)
        ap.add_argument("--port", action="append", default=[])
        a = ap.parse_args(args)
        energy(a.cells, a.net, a.vcd, a.cycles, a.ops, a.port)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
