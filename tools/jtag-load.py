#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Load files into the board's DRAM over JTAGBone, about 5 times faster than
# the UART: the JTAG scans are made here, tools/jtag-load.tcl only plays them
# with Vivado and records the answers, and this script checks the answers.
#   jtag-load.py gen boot.json OUT      writes OUT.scan and OUT.exp
#   vivado -mode batch -source jtag-load.tcl -tclargs OUT    writes OUT.tdo
#   jtag-load.py check OUT
# boot.json is LiteX's {"file": "address"}. After every burst of 255 words its
# last word is read back in the same scan; with FULL=1 in the environment of
# gen, every word is. Wire format: see jtagbone.tcl.
import json, os, sys

BURST, BATCH = 255, 64
FRAME = ["1" + format(b, "08b")[::-1] + "10" for b in range(256)]
IDLE = "10000000000"


def frames(data):
    return "".join([FRAME[b] for b in data])


def head(cmd, n, addr):
    return bytes([cmd, n]) + (addr >> 2).to_bytes(4, "big")


def swap(b):
    """little-endian words of a file as the wire's big-endian words"""
    r = bytearray(len(b))
    for i in range(4):
        r[i::4] = b[3 - i::4]
    return bytes(r)


def gen(cfg, out):
    full = os.environ.get("FULL") == "1"
    base = os.path.dirname(cfg)
    with open(out + ".scan", "w") as fs, open(out + ".exp", "wb") as fe:
        parts, k = [], 0

        def flush():
            nonlocal parts, k
            s = "".join(parts)
            pad = -(len(s) // 11) % 4
            s += IDLE * pad
            fs.write("%d %0*x\n" % (len(s), len(s) // 4, int(s[::-1], 2)))
            parts, k = [], 0

        for name, addr in json.load(open(cfg)).items():
            data = open(os.path.join(base, name), "rb").read()
            data += bytes(-len(data) % 4)
            addr = int(addr, 0)
            for i in range(0, len(data), 4 * BURST):
                w = swap(data[i:i + 4 * BURST])
                n = len(w) // 4
                parts.append(frames(head(1, n, addr + i) + w))
                if full:
                    parts.append(frames(head(2, n, addr + i)) + IDLE * (4 * n + 40))
                    fe.write(w)
                else:
                    parts.append(frames(head(2, 1, addr + i + 4 * n - 4)) + IDLE * 40)
                    fe.write(w[-4:])
                k += 1
                if k == BATCH:
                    flush()
        parts.append(IDLE * 64)
        flush()


def check(out):
    got = bytearray()
    for line in open(out + ".tdo"):
        n, h = line.split()
        n = int(n)
        s = format(int(h, 16), "0%db" % n)[::-1]
        # keep the 8 data bits of the frames whose valid bit is set
        for i in range(0, n, 11):
            if s[i + 9] == "1":
                got.append(int(s[i + 1:i + 9][::-1], 2))
    want = open(out + ".exp", "rb").read()
    if bytes(got) != want:
        bad = next((i for i in range(min(len(got), len(want))) if got[i] != want[i]), min(len(got), len(want)))
        sys.exit("jtag-load: %d bytes read back, %d expected, first difference at %d" % (len(got), len(want), bad))
    print("jtag-load: %d bytes read back, all as written" % len(got))


if sys.argv[1] == "gen":
    gen(sys.argv[2], sys.argv[3])
elif sys.argv[1] == "check":
    check(sys.argv[2])
