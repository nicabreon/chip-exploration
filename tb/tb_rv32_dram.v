// SPDX-License-Identifier: Apache-2.0
// Baseline system S0 of docs/memori-struktur.md: the reference RV32I core
// (rtl/ref/rv32_core.v, unchanged) with the data cache rtl/ref/dcache.v in
// front of DRAM (tb/dram_model.v). While the cache waits for DRAM it stops
// the clock of the core and of its instruction port (a latch clock gate, as
// a chip would have). Code, stack and small data stay in the 64 KiB on-chip
// SRAM at 0, loaded from PROG, as in tb/tb_rv32.v; addresses with bit 31 set
// are DRAM.
// A store to 0x10004 marks the start of the measured region; a store to
// 0x10000 ends the run with the checksum.
// Prints the whole run, then the region alone:
//   cycles instret ireads sreads swrites dhits dmisses holds dram_reads
//   dram_writes dram_acts dram_rowhits checksum
`timescale 1ns / 1ps
`ifndef PROG
`define PROG "target/bench/chase.hex"
`endif
`ifndef MAXCYC
`define MAXCYC 50000000
`endif
`ifndef T_HIT
`define T_HIT 60
`endif
`ifndef T_MISS
`define T_MISS 100
`endif
module tb_rv32_dram;
    reg clk = 0, rst = 1;
    always #5 clk = ~clk;

    wire [31:0]  ia, da, dw, dr;
    wire         ie, de, ret, hold;
    wire [3:0]   dwe;
    reg  [31:0]  ir, sr;
    wire         se;
    wire [31:0]  sa, sw;
    wire [3:0]   swe;
    wire         mreq, mwe, mack, mrv;
    wire [31:0]  maddr;
    wire [511:0] mwd, mrd;
    reg  [31:0]  mem [0:16383];

    // clock gate: the enable is latched while clk is low
    reg  gate_en = 1'b1;
    always @(clk or hold) if (!clk) gate_en = ~hold;
    wire gclk = clk & gate_en;

    rv32_core dut (
        .clk(gclk), .rst(rst),
        .imem_addr(ia), .imem_en(ie), .imem_rdata(ir),
        .dmem_addr(da), .dmem_en(de), .dmem_we(dwe), .dmem_wdata(dw), .dmem_rdata(dr),
        .retire(ret)
    );
    dcache dc (
        .clk(clk), .rst(rst),
        .c_en(de), .c_addr(da), .c_we(dwe), .c_wdata(dw), .c_rdata(dr), .c_hold(hold),
        .s_en(se), .s_addr(sa), .s_we(swe), .s_wdata(sw), .s_rdata(sr),
        .m_req(mreq), .m_we(mwe), .m_addr(maddr), .m_wdata(mwd),
        .m_ack(mack), .m_rvalid(mrv), .m_rdata(mrd)
    );
    dram_model #(.T_HIT(`T_HIT), .T_MISS(`T_MISS)) dram (
        .clk(clk), .m_req(mreq), .m_we(mwe), .m_addr(maddr), .m_wdata(mwd),
        .m_ack(mack), .m_rvalid(mrv), .m_rdata(mrd)
    );

    integer i, cycles = 0, instret = 0, ireads = 0, sreads = 0, swrites = 0;
    integer dhits = 0, dmisses = 0, holds = 0;
    integer m_c, m_i, m_ir, m_sr, m_sw, m_h, m_m, m_hl, m_dr, m_dw, m_da, m_rh;
    reg done = 0, marked = 0;
    reg [31:0] sum;
    initial begin
        for (i = 0; i < 16384; i = i + 1) mem[i] = 32'd0;
        $readmemh(`PROG, mem);
        repeat (3) @(posedge clk);
        rst <= 0;
    end

    always @(posedge gclk) if (ie) ir <= mem[ia[15:2]];

    always @(posedge clk) begin
        if (se) begin
            if (swe != 4'b0) begin
                if (sa == 32'h00010000) begin
                    done <= 1;
                    sum <= sw;
                end else if (sa == 32'h00010004) begin
                    marked <= 1;
                    m_c = cycles; m_i = instret; m_ir = ireads; m_sr = sreads; m_sw = swrites;
                    m_h = dhits; m_m = dmisses; m_hl = holds;
                    m_dr = dram.reads; m_dw = dram.writes; m_da = dram.acts; m_rh = dram.row_hits;
                end else if (sa < 32'h00010000) begin
                    if (swe[0]) mem[sa[15:2]][7:0] <= sw[7:0];
                    if (swe[1]) mem[sa[15:2]][15:8] <= sw[15:8];
                    if (swe[2]) mem[sa[15:2]][23:16] <= sw[23:16];
                    if (swe[3]) mem[sa[15:2]][31:24] <= sw[31:24];
                end
            end else
                sr <= mem[sa[15:2]];
        end
        if (!rst) begin
            cycles <= cycles + 1;
            instret <= instret + (ret & ~hold);
            ireads <= ireads + (ie & ~hold);
            sreads <= sreads + (se & (swe == 4'b0));
            swrites <= swrites + (se & (swe != 4'b0));
            dhits <= dhits + (dc.lookup & dc.hit);
            dmisses <= dmisses + dc.miss;
            holds <= holds + hold;
        end
        if (done) begin
            $display("all cycles %0d instret %0d ireads %0d sreads %0d swrites %0d dhits %0d dmisses %0d holds %0d dram_reads %0d dram_writes %0d dram_acts %0d dram_rowhits %0d checksum %08x",
                     cycles, instret, ireads, sreads, swrites, dhits, dmisses, holds,
                     dram.reads, dram.writes, dram.acts, dram.row_hits, sum);
            if (!marked) begin
                m_c = 0; m_i = 0; m_ir = 0; m_sr = 0; m_sw = 0; m_h = 0; m_m = 0; m_hl = 0;
                m_dr = 0; m_dw = 0; m_da = 0; m_rh = 0;
            end
            $display("region cycles %0d instret %0d ireads %0d sreads %0d swrites %0d dhits %0d dmisses %0d holds %0d dram_reads %0d dram_writes %0d dram_acts %0d dram_rowhits %0d checksum %08x",
                     cycles - m_c, instret - m_i, ireads - m_ir, sreads - m_sr, swrites - m_sw,
                     dhits - m_h, dmisses - m_m, holds - m_hl, dram.reads - m_dr,
                     dram.writes - m_dw, dram.acts - m_da, dram.row_hits - m_rh, sum);
            $finish;
        end
        if (cycles > `MAXCYC) begin
            $display("TIMEOUT cycles %0d instret %0d pc %08x", cycles, instret, ia);
            $finish;
        end
    end
endmodule
