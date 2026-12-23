#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Writes a Verilog module "sim_dram" for tb/tb_kv_speed.v: LiteDRAM's own
# controller and crossbar with the settings of the board (MT41K256M16 at 50 MHz,
# 1:4, 16 data bits), on LiteDRAM's model of the memory chips, with 16 MiB
# (fewer rows, the same row size and timing). Ports of 128 bits, reads and
# writes: 8 for S2, one a bank, and one for the lists.
# LiteDRAM makes two waits longer than the chip needs at the board's slow clock:
# --rfc: after a refresh a 4 Gb chip needs 260 ns. LiteDRAM counts 208 clocks of
#   the DRAM, which are 260 ns at 800 MHz but 1,040 ns at the board's 200 MHz.
# --rrd: between opening two rows LiteDRAM waits 6 clocks, rounded up to two
#   cycles (40 ns). 6 clocks are 7.5 ns at 800 MHz; if that and 4 clocks are what
#   the chip asks for, one cycle (20 ns) is enough. Not checked in its data sheet.
# Needs LiteX's Python environment. Usage: kv-sim-dram.py [--rfc] [--rrd] OUT.v
import re
import sys

from migen import Cat, ClockDomain, If, Module, Record, Signal
from litex.gen.fhdl.verilog import convert
from litedram.core.controller import ControllerSettings, LiteDRAMController
from litedram.core.crossbar import LiteDRAMCrossbar
from litedram.modules import MT41K256M16
from litedram.phy.model import SDRAMPHYModel, get_sdram_phy_settings

CLK, ROWS = 50e6, 1024


class Small(MT41K256M16):
    nrows = ROWS


class Top(Module):
    def __init__(self):
        full = MT41K256M16(CLK, "1:4")
        module = Small(CLK, "1:4")
        # the refresh interval follows from the number of rows: keep the chip's
        module.timing_settings = full.timing_settings
        module.geom_settings.addressbits = full.geom_settings.addressbits
        if "--rfc" in sys.argv:
            module.timing_settings.tRFC = module.ns_to_cycles(260)
        if "--rrd" in sys.argv:
            module.timing_settings.tRRD = 1
        settings = get_sdram_phy_settings("DDR3", 16, CLK)
        self.submodules.phy = SDRAMPHYModel(module, settings=settings, clk_freq=CLK)
        self.submodules.controller = LiteDRAMController(
            phy_settings=settings, geom_settings=module.geom_settings, timing_settings=module.timing_settings,
            clk_freq=CLK, controller_settings=ControllerSettings())
        self.comb += self.controller.dfi.connect(self.phy.dfi)
        self.submodules.crossbar = LiteDRAMCrossbar(self.controller.interface)
        ports = [self.crossbar.get_port(mode="both") for _ in range(9)]
        n, dw, aw = len(ports), ports[0].data_width, len(ports[0].cmd.addr)
        assert dw == 128 and aw == 20, (dw, aw)
        self.ios = set()

        def io(name, width):
            s = Signal(width, name=name)
            self.ios.add(s)
            return s
        self.clk, self.rst = io("clk", 1), io("rst", 1)
        self.clock_domains.cd_sys = ClockDomain()
        self.comb += [self.cd_sys.clk.eq(self.clk), self.cd_sys.rst.eq(self.rst)]
        self.comb += [
            Cat(*[p.cmd.valid for p in ports]).eq(io("cmd_valid", n)),
            io("cmd_ready", n).eq(Cat(*[p.cmd.ready for p in ports])),
            Cat(*[p.cmd.we for p in ports]).eq(io("cmd_we", n)),
            Cat(*[p.cmd.addr for p in ports]).eq(io("cmd_addr", n * aw)),
            Cat(*[p.wdata.valid for p in ports]).eq(io("wdata_valid", n)),
            io("wdata_ready", n).eq(Cat(*[p.wdata.ready for p in ports])),
            Cat(*[p.wdata.data for p in ports]).eq(io("wdata_data", n * dw)),
            Cat(*[p.wdata.we for p in ports]).eq(io("wdata_we", n * dw // 8)),
            io("rdata_valid", n).eq(Cat(*[p.rdata.valid for p in ports])),
            io("rdata_data", dw).eq(ports[0].rdata.data),
            *[p.rdata.ready.eq(1) for p in ports],
        ]
        t = module.timing_settings
        print("latency: read %d, write %d; tRP %s tRCD %s tWR %s tWTR %s tRFC %s tREFI %s tFAW %s tCCD %s tRRD %s tRC %s tRAS %s" % (
            settings.read_latency, settings.write_latency, t.tRP, t.tRCD, t.tWR, t.tWTR, t.tRFC, t.tREFI, t.tFAW, t.tCCD, t.tRRD, t.tRC, t.tRAS))


def once(text):
    """Each combinational block gives its signals one value a run.

    LiteX writes a default first and the value after it. In iverilog both count as
    changes, and two blocks that read each other's signals wake each other for ever.
    So a block works on copies and hands them over at its end. It then runs again
    until nothing changes: what it hands over may come back to it through a wire
    (a memory's address and data), and iverilog does not wake a block for that."""
    width = {m[2]: m[1] or "" for m in re.finditer(r"(?m)^(?:output )?\s*(?:reg|wire)\s+(?:signed\s+)?(\[[^\]]+\])?\s*(\w+)", text)}
    out, new, block = [], [], None
    for line in text.split("\n"):
        if line == "always @(*) begin":
            block, names = [], []
        elif block is not None and line == "end":
            new += ["reg %s %s_c;" % (width[n], n) for n in names] + ["reg again%d;" % len(out)]
            again = "again%d" % len(out)
            out += ["always @(*) begin", "    %s = 1'b1;" % again, "    while (%s) begin" % again] + block + [
                "    %s = {%s} !== {%s};" % (again, ", ".join(names), ", ".join(n + "_c" for n in names))] + [
                "    %s = %s_c;" % (n, n) for n in names] + ["    end", "end"]
            block = None
        elif block is not None:
            m = re.match(r"(\s+)(\w+)((?:\[[^\]]*\])?\s*=\s.*)$", line)
            if m:
                if m[2] not in names:
                    names.append(m[2])
                line = m[1] + m[2] + "_c" + m[3]
            else:
                assert not re.search(r"[^=!<>]=[^=]", line), line
            block.append(line)
        else:
            out.append(line)
    i = next(i for i, x in enumerate(out) if x.startswith(");"))
    return "\n".join(out[:i + 1] + new + out[i + 1:])


top = Top()
text = once(str(convert(top, ios=top.ios, name="sim_dram")))
open(sys.argv[-1], "w").write(text)
