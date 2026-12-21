#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Dataflow model of the stage-6 B programs on the sea of cells
(docs/comparison.md).

Runs a program's RV32I binary (target/bench/NAME.bin) instruction by
instruction and charges what the same computation costs as a dataflow graph
whose nodes sit in cells:

- every executed instruction is one node firing, except unconditional jumps
  (`jal x0`), which are only wiring in a graph;
- a value crossing a conditional branch passes a STEER node: when a register
  defined before the branch is read inside the branch's region (up to the
  branch's immediate post-dominator), one steer fires for each open region
  the value has not yet crossed. Loop-invariant values are thus steered once
  an iteration, as in steer-based dataflow machines. Callee-saved register
  spills in prologues are exempt (a graph keeps those values in place);
- every operand read is one token delivered, a steer takes two (value and
  predicate), a node with no input takes one trigger token, a load sends a
  request and receives a reply;
- time: a node fires one cycle after its last input arrives, a token takes
  HOPS cycles, a static node fires at most once a cycle, memory operations
  go in program order through one SRAM port (no alias analysis, as a
  wave-ordered memory would), a node with no input waits for the innermost
  branch. No speculation: that is the point.

With --hops 0 all nodes share one cell, which fires one node a cycle.

Prints JSON: instructions, firings by kind, steers, tokens, memory ops,
cycles.
"""
import argparse
import bisect
import json
import re
import sys

MASK = 0xFFFFFFFF


def sx(v, bits):
    v &= (1 << bits) - 1
    return v - (1 << bits) if v >> (bits - 1) else v


def decode(w):
    op = w & 0x7F
    rd = (w >> 7) & 31
    f3 = (w >> 12) & 7
    rs1 = (w >> 15) & 31
    rs2 = (w >> 20) & 31
    f7 = w >> 25
    if op == 0x37:
        return ("lui", rd, 0, 0, w & 0xFFFFF000, f3, f7)
    if op == 0x17:
        return ("auipc", rd, 0, 0, w & 0xFFFFF000, f3, f7)
    if op == 0x6F:
        imm = sx(((w >> 31) << 20) | (((w >> 12) & 0xFF) << 12) | (((w >> 20) & 1) << 11) | (((w >> 21) & 0x3FF) << 1), 21)
        return ("jal", rd, 0, 0, imm, f3, f7)
    if op == 0x67:
        return ("jalr", rd, rs1, 0, sx(w >> 20, 12), f3, f7)
    if op == 0x63:
        imm = sx(((w >> 31) << 12) | (((w >> 7) & 1) << 11) | (((w >> 25) & 0x3F) << 5) | (((w >> 8) & 0xF) << 1), 13)
        return ("br", 0, rs1, rs2, imm, f3, f7)
    if op == 0x03:
        return ("ld", rd, rs1, 0, sx(w >> 20, 12), f3, f7)
    if op == 0x23:
        return ("st", 0, rs1, rs2, sx(((w >> 25) << 5) | ((w >> 7) & 31), 12), f3, f7)
    if op == 0x13:
        return ("opi", rd, rs1, 0, sx(w >> 20, 12), f3, f7)
    if op == 0x33:
        return ("op", rd, rs1, rs2, 0, f3, f7)
    return ("nop", 0, 0, 0, 0, f3, f7)


def alu(f3, alt, a, b):
    sh = b & 31
    if f3 == 0:
        return (a - b if alt else a + b) & MASK
    if f3 == 1:
        return (a << sh) & MASK
    if f3 == 2:
        return int(sx(a, 32) < sx(b, 32))
    if f3 == 3:
        return int(a < b)
    if f3 == 4:
        return a ^ b
    if f3 == 5:
        return (sx(a, 32) >> sh) & MASK if alt else a >> sh
    if f3 == 6:
        return a | b
    return a & b


def functions(dis):
    """Function start addresses from an objdump listing."""
    starts = []
    for line in open(dis):
        m = re.match(r"^([0-9a-f]+) <([^>]+)>:", line)
        if m:
            starts.append(int(m.group(1), 16))
    return sorted(starts)


def ipdoms(mem, starts, text_end):
    """Immediate post-dominator of every conditional branch, per function, on
    the instruction-level CFG (EXIT = -1)."""
    res = {}
    bounds = starts + [text_end]
    for fi in range(len(starts)):
        lo, hi = bounds[fi], bounds[fi + 1]
        pcs = list(range(lo, hi, 4))
        succ = {}
        for pc in pcs:
            w = int.from_bytes(mem[pc:pc + 4], "little")
            k, rd, _, _, imm, _, _ = decode(w)
            s = []
            if k == "br":
                s = [pc + 4, pc + imm]
            elif k == "jal" and rd == 0 and imm == 0:
                s = []  # the closing `j .` of done(): the program's end
            elif k == "jal" and rd == 0:
                s = [pc + imm]
            elif k == "jalr" and rd == 0:
                s = []
            else:
                s = [pc + 4]
            succ[pc] = [x if lo <= x < hi else -1 for x in s] or [-1]
        # post-dominator sets by iteration
        allset = frozenset(pcs + [-1])
        pdom = {pc: allset for pc in pcs}
        pdom[-1] = frozenset([-1])
        changed = True
        while changed:
            changed = False
            for pc in reversed(pcs):
                inter = None
                for s in succ[pc]:
                    inter = pdom[s] if inter is None else inter & pdom[s]
                new = frozenset([pc]) | inter
                if new != pdom[pc]:
                    pdom[pc] = new
                    changed = True
        for pc in pcs:
            w = int.from_bytes(mem[pc:pc + 4], "little")
            if decode(w)[0] != "br":
                continue
            cands = pdom[pc] - {pc}
            # the immediate one is post-dominated by all the others
            best = None
            for c in cands:
                if all(o == c or o in (pdom[c] if c != -1 else {-1}) for o in cands):
                    best = c
            res[pc] = best if best is not None else -1
    return res


def run(binf, dis, hops, consts=frozenset(), max_steps=5_000_000):
    """consts: static ALU instructions (pc) whose result never changes; a
    graph folds them into their readers' immediates (no firing, no token,
    no steer). Pass the `varying` result of a first run to compute it."""
    mem = bytearray(65536)
    data = open(binf, "rb").read()
    mem[:len(data)] = data
    starts = functions(dis)
    text_end = 0
    for line in open(dis):
        m = re.match(r"^\s+([0-9a-f]+):\s+[0-9a-f]{8}\s", line)
        if m:
            text_end = max(text_end, int(m.group(1), 16) + 4)
    ipd = ipdoms(mem, starts, text_end)
    dec = {}

    regs = [0] * 32
    regs[2] = 0x10000
    avail = [0] * 32      # cycle the register's latest value reaches its readers
    mark = [-1] * 32      # dynamic index of its definition or last steer
    regions = []          # open branch regions: [k, ipdom, depth, t_pred]
    region_ks = []
    last_fire = {}
    last_mem = 0
    depth = 0
    counts = dict(instr=0, alu=0, branch=0, mem=0, call=0, jump_free=0, folded=0, steer=0, copy=0,
                  tokens=0)
    # fan-out: a node has two destinations (rtl/cell/df_pe.v), so a value
    # read k > 2 times needs k - 2 copy nodes. A value's version changes when
    # it is defined or steered.
    reads = [0] * 32
    src = [None] * 32
    copies_at = {}        # static producer -> most copies it needed
    fired = set()
    steer_nodes = set()

    def new_version(r, sid):
        extra = reads[r] - 2
        if extra > 0:
            counts["copy"] += extra
            if src[r] is not None and copies_at.get(src[r], 0) < extra:
                copies_at[src[r]] = extra
        reads[r] = 0
        src[r] = sid
    isconst = [False] * 32
    first_out = {}
    varying = set()
    tmax = 0
    one_cell_t = 0        # --hops 0: one cell, one firing a cycle
    pc = 0
    k = 0
    checksum = None
    spill_regs = {1, 8, 9} | set(range(18, 28))  # ra, s0..s11

    while k < max_steps:
        # close regions whose post-dominator is reached at this depth
        while regions and regions[-1][2] == depth and regions[-1][1] == pc:
            regions.pop()
            region_ks.pop()
        w = dec.get(pc)
        if w is None:
            w = dec[pc] = decode(int.from_bytes(mem[pc:pc + 4], "little"))
        kind, rd, rs1, rs2, imm, f3, f7 = w
        srcs = []
        if kind in ("jalr", "ld", "opi"):
            srcs = [rs1]
        elif kind in ("br", "st", "op"):
            srcs = [rs1, rs2]
        srcs = [r for r in srcs if r != 0 and not isconst[r]]
        spill = kind == "st" and rs1 == 2 and rs2 in spill_regs
        folded = pc in consts and kind in ("lui", "auipc", "opi", "op")

        # operands through steers
        t_in = 0
        for r in ([] if folded else srcs):
            if not (spill and r == rs2):
                i = bisect.bisect_right(region_ks, mark[r])
                for reg in regions[i:]:
                    avail[r] = max(avail[r], reg[3]) + 1 + hops
                    counts["steer"] += 1
                    counts["tokens"] += 2
                    tmax = max(tmax, avail[r])
                    reads[r] += 1
                    new_version(r, ("steer", reg[4], r))
                    steer_nodes.add((reg[4], r))
                if i < len(regions):
                    mark[r] = k
            t_in = max(t_in, avail[r])
            counts["tokens"] += 1
            reads[r] += 1
        free = (kind == "jal" and rd == 0) or folded
        if not srcs and not free:
            counts["tokens"] += 1  # trigger
            if regions:
                t_in = max(t_in, regions[-1][3] + 1 + hops)
        t = max(t_in, last_fire.get(pc, -1) + 1) + 1
        if not free:
            last_fire[pc] = t
            one_cell_t += 1
            fired.add(pc)

        a, b = regs[rs1], regs[rs2]
        nxt = (pc + 4) & MASK
        out = None
        t_out = t + hops
        if kind == "lui":
            out = imm
            counts["alu"] += 1
        elif kind == "auipc":
            out = (pc + imm) & MASK
            counts["alu"] += 1
        elif kind == "jal":
            if rd:
                out = nxt
                counts["call"] += 1
                depth += 1
            else:
                counts["jump_free"] += 1
            nxt = (pc + imm) & MASK
        elif kind == "jalr":
            out = nxt if rd else None
            nxt = (a + imm) & ~1 & MASK
            counts["call"] += 1
            if rd == 0 and rs1 == 1:
                while regions and regions[-1][2] == depth:
                    regions.pop()
                    region_ks.pop()
                depth -= 1
            elif rd:
                depth += 1
        elif kind == "br":
            sa, sb = sx(a, 32), sx(b, 32)
            c = [a == b, a != b, None, None, sa < sb, sa >= sb, a < b, a >= b][f3]
            if c:
                nxt = (pc + imm) & MASK
            counts["branch"] += 1
            regions.append([k, ipd.get(pc, -1), depth, t, pc])
            region_ks.append(k)
        elif kind in ("ld", "st"):
            counts["mem"] += 1
            counts["tokens"] += 1 if kind == "st" else 2
            tm = max(t + hops, last_mem + 1)
            last_mem = tm
            addr = (a + imm) & MASK
            if kind == "st":
                if addr == 0x10000:
                    counts["instr"] += 1
                    checksum = b
                    break
                n = 1 << (f3 & 3)
                mem[addr:addr + n] = (b & ((1 << (8 * n)) - 1)).to_bytes(n, "little")
            else:
                n = 1 << (f3 & 3)
                v = int.from_bytes(mem[addr:addr + n], "little")
                out = v if f3 & 4 or n == 4 else sx(v, 8 * n) & MASK
                t_out = tm + 1 + hops
            tmax = max(tmax, tm)
        elif kind == "opi":
            alt = (f3 == 5) and (imm >> 10) & 1
            out = alu(f3, alt, a, imm & MASK)
            counts["alu"] += 1
        elif kind == "op":
            out = alu(f3, (f7 >> 5) & 1, a, b)
            counts["alu"] += 1
        if kind in ("lui", "auipc", "opi", "op") and rd:
            if first_out.setdefault(pc, out) != out:
                varying.add(pc)
        if folded:
            counts["folded"] += 1
            counts["alu"] -= 1
        if out is not None and rd:
            new_version(rd, None if folded else pc)
            regs[rd] = out
            isconst[rd] = folded
            avail[rd] = 0 if folded else t_out
            mark[rd] = k
        if not folded:
            tmax = max(tmax, t_out)
        counts["instr"] += 1
        pc = nxt
        k += 1
    for r in range(32):
        new_version(r, None)
    firings = counts["instr"] - counts["jump_free"] - counts["folded"] + counts["steer"] + counts["copy"]
    cycles = tmax if hops else max(one_cell_t + counts["steer"] + counts["copy"], tmax)
    static = len(fired) + len(steer_nodes) + sum(copies_at.values())
    res = dict(counts, firings=firings, cycles=cycles, hops=hops, checksum="%08x" % checksum,
               static_nodes=static, open_regions=len(regions))
    # ALU instructions that always gave the same value, sp excluded (frames)
    cand = frozenset(p for p in first_out if p not in varying and dec[p][1] != 2)
    return res, cand


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("bin")
    ap.add_argument("dis")
    ap.add_argument("--hops", type=int, default=1)
    ap.add_argument("--no-fold", action="store_true", help="keep constants as firing nodes")
    a = ap.parse_args()
    res, cand = run(a.bin, a.dis, a.hops)
    if not a.no_fold:
        res, _ = run(a.bin, a.dis, a.hops, consts=cand)
    print(json.dumps(res))


if __name__ == "__main__":
    sys.exit(main())
