#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# LiteX SoC for the Nexys Video with the walker beside the DDR3 controller
# (rtl/board/walker_litedram.v): the litex-boards target plus
# - the walker's registers at 0x13000000 on the main bus, its reads on
#   LiteDRAM native ports of its own, one for each bank, and its batches
#   (rtl/board/walk_batch.v) on Rocket's coherent DMA port, shared with
#   JTAGBone;
# - the walker that owns its table (S2, rtl/board/kv_litedram.v): registers at
#   0x13001000, eight more native ports (reads and writes), its lists on the
#   same DMA port; --kv-contexts 8, 16 or 32, 0 leaves it out; --kv-lines 4 or 8
#   lines of the list of operations in flight;
# - the 8 LEDs as a bar of DRAM reads in flight (walker + CPU), counted at the
#   DRAM controller's ports;
# - JTAGBone: the PC as a bus master over the programming cable. Rocket keeps
#   DRAM off the main bus, so addresses from 0x80000000 go through the CPU's
#   coherent DMA port and the others to the main bus.
# The CPU is Rocket (--cpu-type rocket, in order) or NaxRiscv (--cpu-type
# naxriscv, out of order), with the same address map except the CLINT and PLIC,
# so the same programs run on both.
# Takes the options of litex_boards.targets.digilent_nexys_video that we use.
import os

from migen import *

from litex.build.parser import LiteXArgumentParser
from litex.soc.cores import uart
from litex.soc.cores.jtag import JTAGPHY
from litex.soc.integration.builder import Builder
from litex.soc.integration.soc import SoCRegion
from litex.soc.interconnect import axi, wishbone

from litex.soc.cores.cpu.naxriscv import NaxRiscv

from litedram.modules import MT41K256M16, _SpeedgradeTimings

from litex_boards.platforms import digilent_nexys_video
from litex_boards.targets import digilent_nexys_video as target
from litex_boards.targets.digilent_nexys_video import BaseSoC

RTL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "rtl")
WALKER_BASE = 0x13000000
KV_BASE = 0x13001000
DRAM_BASE = 0x80000000


def right_refresh():
    """260 ns after a refresh, as a 4 Gb chip needs. LiteDRAM gives 208 clocks of the DRAM,
    the same at 800 MHz, but 1,040 ns at the 200 MHz of this board: 13% of all time."""
    class Module(MT41K256M16):
        speedgrade_timings = {"default": _SpeedgradeTimings(
            tRP=13.75, tRCD=13.75, tWR=13.75, tRFC=(None, 260), tFAW=(None, 40), tRAS=35)}
    old, new = [m(50e6, "1:4").timing_settings for m in (MT41K256M16, Module)]
    assert old.tRFC == 52 and new.tRFC == 14, (old.tRFC, new.tRFC)
    assert all(getattr(old, k) == getattr(new, k) for k in ("tRP", "tRCD", "tWR", "tREFI", "tWTR", "tFAW", "tCCD", "tRRD", "tRC", "tRAS"))
    Module.__name__ = MT41K256M16.__name__
    target.MT41K256M16 = Module


def dma_masters():
    """LiteX's bridge, S1, S2, and S2 again for the lines 4 to 7 of its list (reads only).

    A master has 2 id bits; the arbiter puts its number in the other two."""
    masters = [axi.AXIInterface(data_width=64, address_width=32, id_width=2) for _ in range(3)]
    return masters + [axi.AXIInterface(data_width=64, address_width=32, id_width=2, mode="r")]


def nax_address_map():
    """Rocket's addresses for NaxRiscv (its CLINT and PLIC are fixed at 0xf001_0000 and 0xf0c0_0000)."""
    NaxRiscv.io_regions = {0x12000000: 0x02000000, 0xf0000000: 0x10000000}
    NaxRiscv.mem_map = property(lambda self: {
        "rom": 0x00000000, "sram": 0x11000000, "csr": 0x12000000, "main_ram": DRAM_BASE,
        "clint": 0xf0010000, "plic": 0xf0c00000})


def share_dma_port_nax(cpu):
    """The same for NaxRiscv, whose DMA port is AXI already."""
    port = axi.AXIInterface(data_width=64, address_width=32, id_width=4)
    prefix = "dma_bus_"
    moved = 0
    for name in list(cpu.cpu_params):
        if name[2:].startswith(prefix):
            field = name[2 + len(prefix):]
            ch = next(c for c in ("aw", "ar", "w", "b", "r") if field.startswith(c))
            cpu.cpu_params[name] = getattr(getattr(port, ch), field[len(ch):])
            moved += 1
    assert moved == 37, moved
    lite, walk, kv, kv_more = dma_masters()
    for ch in ("aw", "w", "ar"):
        cpu.comb += getattr(cpu.dma_bus, ch).connect(getattr(lite, ch))
    for ch in ("b", "r"):
        cpu.comb += getattr(lite, ch).connect(getattr(cpu.dma_bus, ch))
    cpu.submodules += axi.AXIArbiter([lite, walk, kv, kv_more], port, interleave=True)
    return walk, kv, kv_more


def share_dma_port(cpu):
    """Put more AXI masters beside LiteX's Wishbone bridge on Rocket's DMA port."""
    port = axi.AXIInterface(data_width=64, address_width=32, id_width=4)
    prefix = "l2_frontend_bus_axi4_0_"
    moved = 0
    for name in list(cpu.cpu_params):
        if name[2:].startswith(prefix):
            channel, field = name[2 + len(prefix):].split("_", 1)
            cpu.cpu_params[name] = getattr(getattr(port, channel), field.replace("bits_", ""))
            moved += 1
    assert moved == 37, moved
    lite, walk, kv, kv_more = dma_masters()
    for ch in ("aw", "w", "ar"):
        cpu.comb += getattr(cpu.l2fb_axi, ch).connect(getattr(lite, ch), omit={"id"})
    for ch in ("b", "r"):
        cpu.comb += getattr(lite, ch).connect(getattr(cpu.l2fb_axi, ch), omit={"id"})
    cpu.submodules += axi.AXIArbiter([lite, walk, kv, kv_more], port, interleave=True)
    return walk, kv, kv_more


def add_walker(soc, kv_contexts, kv_lines):
    masters = soc.sdram.crossbar.masters
    assert len(masters) == 1, "expected the CPU's DRAM port only"
    cpu = masters[0]
    # one port for each bank: the crossbar lets a port use one bank at a time
    ports = [soc.sdram.crossbar.get_port(mode="read") for _ in range(8)]
    port = ports[0]
    assert port.data_width == 128, port.data_width
    aw = len(port.cmd.addr)
    ctl = soc.sdram.controller.settings
    assert ctl.address_mapping == "ROW_BANK_COL" and ctl.geom.bankbits == 3
    bank_lsb = ctl.geom.colbits - 3        # bursts of 8
    for p in ports:
        soc.comb += p.cmd.we.eq(0)
    assert 16 * 2**aw == soc.bus.regions["main_ram"].size, aw

    bus = wishbone.Interface(data_width=32, adr_width=30, addressing="word")
    soc.bus.add_slave("walker", bus, region=SoCRegion(origin=WALKER_BASE, size=0x1000, cached=False))
    nax = soc.cpu.name == "naxriscv"
    dma, kv_dma, kv_more = share_dma_port_nax(soc.cpu) if nax else share_dma_port(soc.cpu)
    for ch in (dma.ar, dma.aw, kv_dma.ar, kv_dma.aw, kv_more.ar):      # beats of 8 bytes; writes 8 beats
        soc.comb += [ch.size.eq(3), ch.burst.eq(axi.BURST_INCR)]
    soc.comb += [dma.aw.len.eq(7), kv_dma.aw.len.eq(7), kv_dma.ar.len.eq(7), kv_more.ar.len.eq(7)]
    ar_id = Signal(3)                      # one a line: LiteX takes the name from it
    kv_in_flight = Signal(6)
    soc.comb += dma.ar.id.eq(ar_id)        # 0 to 3 only
    # walk_clean watches what the CPU's caches and the DMA port ask of memory
    mem = soc.cpu.memory_buses[0]
    beats = 64 // (mem.data_width // 8)
    soc.comb += dma.aw.id.eq(2)
    leds = Signal(8)
    soc.comb += soc.platform.request_all("user_led").eq(leds)
    soc.specials += Instance("walker_litedram",
        name          = "walker_litedram",
        p_AW          = aw,
        p_BANK_LSB    = bank_lsb,
        p_UPGRADE     = int(nax),          # its hub grants writes without a memory read
        i_clk         = ClockSignal("sys"),
        i_rst         = ResetSignal("sys"),
        i_wb_adr      = bus.adr,
        i_wb_dat_w    = bus.dat_w,
        o_wb_dat_r    = bus.dat_r,
        i_wb_sel      = bus.sel,
        i_wb_cyc      = bus.cyc,
        i_wb_stb      = bus.stb,
        i_wb_we       = bus.we,
        o_wb_ack      = bus.ack,
        o_cmd_valid   = Cat(*[p.cmd.valid for p in ports]),
        i_cmd_ready   = Cat(*[p.cmd.ready for p in ports]),
        o_cmd_addr    = Cat(*[p.cmd.addr for p in ports]),
        i_rdata_valid = Cat(*[p.rdata.valid for p in ports]),
        o_rdata_ready = Cat(*[p.rdata.ready for p in ports]),
        i_rdata_data  = port.rdata.data,   # the same for all ports
        i_cpu_rd_issue = cpu.cmd.valid & cpu.cmd.ready & ~cpu.cmd.we,
        i_cpu_rd_done  = cpu.rdata.valid & cpu.rdata.ready,
        o_leds        = leds,
        i_other_in    = kv_in_flight,
        i_cpu_ar      = mem.ar.valid & mem.ar.ready,
        i_cpu_ar_addr = mem.ar.addr,
        i_cpu_ar_line = (mem.ar.len == beats - 1) & (mem.ar.size == log2_int(mem.data_width // 8)),
        i_cpu_aw      = mem.aw.valid & mem.aw.ready,
        i_cpu_aw_addr = mem.aw.addr,
        i_cpu_b       = mem.b.valid & mem.b.ready,
        o_ar_valid    = dma.ar.valid,
        i_ar_ready    = dma.ar.ready,
        o_ar_addr     = dma.ar.addr,
        o_ar_id       = ar_id,
        o_ar_len      = dma.ar.len,
        i_r_valid     = dma.r.valid,
        o_r_ready     = dma.r.ready,
        i_r_data      = dma.r.data,
        i_r_id        = Cat(dma.r.id, Constant(0, 1)),
        o_aw_valid    = dma.aw.valid,
        i_aw_ready    = dma.aw.ready,
        o_aw_addr     = dma.aw.addr,
        o_w_valid     = dma.w.valid,
        i_w_ready     = dma.w.ready,
        o_w_data      = dma.w.data,
        o_w_strb      = dma.w.strb,
        o_w_last      = dma.w.last,
        i_b_valid     = dma.b.valid,
        o_b_ready     = dma.b.ready,
    )
    soc.platform.add_source(os.path.abspath(os.path.join(RTL, "ref", "walker.v")))
    soc.platform.add_source(os.path.abspath(os.path.join(RTL, "board", "walk_batch.v")))
    soc.platform.add_source(os.path.abspath(os.path.join(RTL, "board", "walk_clean.v")))
    soc.platform.add_source(os.path.abspath(os.path.join(RTL, "board", "walker_litedram.v")))
    if kv_contexts:
        add_kv(soc, kv_dma, kv_more, kv_in_flight, kv_contexts, kv_lines, aw, bank_lsb)


def add_kv(soc, dma, more, in_flight, contexts, lines, aw, bank_lsb):
    """The walker that owns its table (S2) beside S1."""
    ports = [soc.sdram.crossbar.get_port(mode="both") for _ in range(8)]
    bus = wishbone.Interface(data_width=32, adr_width=30, addressing="word")
    soc.bus.add_slave("kv", bus, region=SoCRegion(origin=KV_BASE, size=0x1000, cached=False))
    soc.comb += dma.aw.id.eq(0)
    # lines 0 to 3 as one master, 4 to 7 as the other
    idw = log2_int(lines)
    ar_valid = Signal()                    # one a line: LiteX takes the names from here
    ar_ready = Signal()
    ar_addr = Signal(32)
    ar_id = Signal(idw)
    r_valid = Signal()
    r_ready = Signal()
    r_data = Signal(64)
    r_id = Signal(idw)
    high = ar_id[2] if lines == 8 else Constant(0, 1)
    soc.comb += [
        dma.ar.valid.eq(ar_valid & ~high), more.ar.valid.eq(ar_valid & high),
        ar_ready.eq(Mux(high, more.ar.ready, dma.ar.ready)),
        dma.ar.addr.eq(ar_addr), more.ar.addr.eq(ar_addr),
        dma.ar.id.eq(ar_id[:2]), more.ar.id.eq(ar_id[:2]),
        # the port gives one beat a cycle, so never to both
        r_valid.eq(dma.r.valid | more.r.valid), dma.r.ready.eq(r_ready), more.r.ready.eq(r_ready),
        r_data.eq(Mux(more.r.valid, more.r.data, dma.r.data)),
        r_id.eq(Cat(Mux(more.r.valid, more.r.id, dma.r.id), more.r.valid)),
    ]
    soc.specials += Instance("kv_litedram",
        name          = "kv_litedram",
        p_AW          = aw,
        p_BANK_LSB    = bank_lsb,
        p_C           = contexts,
        p_CW          = log2_int(contexts),
        p_NLW         = idw,
        i_clk         = ClockSignal("sys"),
        i_rst         = ResetSignal("sys"),
        i_wb_adr      = bus.adr,
        i_wb_dat_w    = bus.dat_w,
        o_wb_dat_r    = bus.dat_r,
        i_wb_cyc      = bus.cyc,
        i_wb_stb      = bus.stb,
        i_wb_we       = bus.we,
        o_wb_ack      = bus.ack,
        o_cmd_valid   = Cat(*[p.cmd.valid for p in ports]),
        i_cmd_ready   = Cat(*[p.cmd.ready for p in ports]),
        o_cmd_we      = Cat(*[p.cmd.we for p in ports]),
        o_cmd_addr    = Cat(*[p.cmd.addr for p in ports]),
        o_wdata_valid = Cat(*[p.wdata.valid for p in ports]),
        i_wdata_ready = Cat(*[p.wdata.ready for p in ports]),
        o_wdata_data  = Cat(*[p.wdata.data for p in ports]),
        o_wdata_we    = Cat(*[p.wdata.we for p in ports]),
        i_rdata_valid = Cat(*[p.rdata.valid for p in ports]),
        o_rdata_ready = Cat(*[p.rdata.ready for p in ports]),
        i_rdata_data  = ports[0].rdata.data,   # the same for all ports
        o_in_flight   = in_flight,
        o_ar_valid    = ar_valid,
        i_ar_ready    = ar_ready,
        o_ar_addr     = ar_addr,
        o_ar_id       = ar_id,
        i_r_valid     = r_valid,
        o_r_ready     = r_ready,
        i_r_data      = r_data,
        i_r_id        = r_id,
        o_aw_valid    = dma.aw.valid,
        i_aw_ready    = dma.aw.ready,
        o_aw_addr     = dma.aw.addr,
        o_w_valid     = dma.w.valid,
        i_w_ready     = dma.w.ready,
        o_w_data      = dma.w.data,
        o_w_strb      = dma.w.strb,
        o_w_last      = dma.w.last,
        i_b_valid     = dma.b.valid,
        o_b_ready     = dma.b.ready,
    )
    soc.platform.add_source(os.path.abspath(os.path.join(RTL, "ref", "kv_walker.v")))
    soc.platform.add_source(os.path.abspath(os.path.join(RTL, "board", "kv_litedram.v")))


def add_jtagbone(soc):
    phy = JTAGPHY(device=soc.platform.device, chain=1, platform=soc.platform)
    bone = uart.UARTBone(phy=phy, clk_freq=soc.sys_clk_freq, address_width=32)
    io = wishbone.Interface(data_width=32, adr_width=30, addressing="word")
    mem = wishbone.Interface(data_width=32, adr_width=30, addressing="word")
    soc.jtagbone_phy = phy
    soc.jtagbone = bone
    soc.jtagbone_decoder = wishbone.Decoder(bone.wishbone, [
        (lambda a: ~a[29], io),
        (lambda a: a[29], mem),
    ], register=True)
    soc.bus.add_master("jtagbone_io", io)
    soc.dma_bus.add_master("jtagbone_mem", mem)


def main():
    parser = LiteXArgumentParser(platform=digilent_nexys_video.Platform, description=__doc__)
    parser.add_target_argument("--sys-clk-freq", default=50e6, type=float, help="System clock frequency.")
    parser.add_target_argument("--with-sdcard", action="store_true", help="Enable SDCard support.")
    parser.add_target_argument("--kv-contexts", default=8, type=int, help="Operations S2 walks at once (8, 16 or 32; 0: no S2).")
    parser.add_target_argument("--kv-lines", default=4, type=int, help="Lines of its list in flight (4 or 8).")
    nax_address_map()
    right_refresh()
    args = parser.parse_args()
    soc = BaseSoC(toolchain=args.toolchain, sys_clk_freq=args.sys_clk_freq,
                  with_led_chaser=False, **parser.soc_argdict)
    # Keep the CSR addresses of the target with its LED chaser (location 3),
    # which the device tree and OpenSBI use: the UART stays at 0x12003800.
    for name, n in (("sdcard", 4), ("sdram", 5), ("timer0", 6), ("uart", 7)):
        soc.csr.locs.pop(name, None)       # NaxRiscv's defaults
        soc.csr.add(name, n=n)
    if args.with_sdcard:
        soc.add_sdcard()
    add_walker(soc, args.kv_contexts, args.kv_lines)
    add_jtagbone(soc)
    builder = Builder(soc, **parser.builder_argdict)
    if args.build:
        builder.build(**parser.toolchain_argdict)


if __name__ == "__main__":
    main()
