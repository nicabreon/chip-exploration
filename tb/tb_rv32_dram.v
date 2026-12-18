// SPDX-License-Identifier: Apache-2.0
// Systems S0 and S0+ of docs/memori-struktur.md: the reference RV32I core
// (rtl/ref/rv32_core.v, unchanged) with the data cache rtl/ref/dcache.v in
// front of DRAM (tb/dram_model.v). S0 and S0+ differ only in the program:
// S0+ programs carry prefetch hints. While the cache waits for DRAM it stops
// the clock of the core and of its instruction port (a latch clock gate, as
// a chip would have). Code, stack and small data stay in the 64 KiB on-chip
// SRAM at 0, loaded from PROG, as in tb/tb_rv32.v; addresses with bit 31 set
// are DRAM.
// A store to 0x10004 marks the start of the measured region; a store to
// 0x10000 ends the run with the checksum. A program may mark more than once:
// each later mark prints a "phase" line for the stretch since the previous
// mark, and "region" is then the stretch from the last mark to the end.
// Prints the whole run ("all"), then the region alone ("region"):
//   cycles instret ireads sreads swrites dhits dmisses pfs pfsent holds
//   dram_reads dram_writes dram_acts dram_rowhits checksum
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
`ifndef MSHRS
`define MSHRS 8
`endif
`ifndef MW
`define MW 3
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
    wire         mreq, mwe, mrv;
    wire [3:0]   mid, mrid;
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
    dcache #(.MSHRS(`MSHRS), .MW(`MW)) dc (
        .clk(clk), .rst(rst),
        .c_en(de), .c_addr(da), .c_we(dwe), .c_wdata(dw), .c_rdata(dr), .c_hold(hold),
        .s_en(se), .s_addr(sa), .s_we(swe), .s_wdata(sw), .s_rdata(sr),
        .m_req(mreq), .m_we(mwe), .m_addr(maddr), .m_wdata(mwd), .m_id(mid),
        .m_rvalid(mrv), .m_rid(mrid), .m_rdata(mrd)
    );
    dram_model #(.T_HIT(`T_HIT), .T_MISS(`T_MISS)) dram (
        .clk(clk), .m_req(mreq), .m_we(mwe), .m_addr(maddr), .m_wdata(mwd), .m_id(mid),
        .m_rvalid(mrv), .m_rid(mrid), .m_rdata(mrd)
    );

    // counters: 0 cycles, 1 instret, 2 ireads, 3 sreads, 4 swrites, 5 dhits,
    // 6 dmisses, 7 pfs, 8 pfsent, 9 holds; DRAM ones are read from the model
    integer c [0:9];
    integer m [0:13];
    integer i;
    reg done = 0, marked = 0;
    reg [31:0] sum;
    initial begin
        for (i = 0; i < 16384; i = i + 1) mem[i] = 32'd0;
        for (i = 0; i < 10; i = i + 1) c[i] = 0;
        for (i = 0; i < 14; i = i + 1) m[i] = 0;
        $readmemh(`PROG, mem);
        repeat (3) @(posedge clk);
        rst <= 0;
    end

    always @(posedge gclk) if (ie) ir <= mem[ia[15:2]];

    task snap;
        begin
            for (i = 0; i < 10; i = i + 1) m[i] = c[i];
            m[10] = dram.reads; m[11] = dram.writes; m[12] = dram.acts; m[13] = dram.row_hits;
        end
    endtask
    task show(input integer region, input integer base);
        begin
            if (region == 2) $write("phase ");
            else if (region) $write("region ");
            else $write("all ");
            $display("cycles %0d instret %0d ireads %0d sreads %0d swrites %0d dhits %0d dmisses %0d pfs %0d pfsent %0d holds %0d dram_reads %0d dram_writes %0d dram_acts %0d dram_rowhits %0d checksum %08x",
                     c[0] - base * m[0], c[1] - base * m[1], c[2] - base * m[2],
                     c[3] - base * m[3], c[4] - base * m[4], c[5] - base * m[5],
                     c[6] - base * m[6], c[7] - base * m[7], c[8] - base * m[8], c[9] - base * m[9],
                     dram.reads - base * m[10], dram.writes - base * m[11],
                     dram.acts - base * m[12], dram.row_hits - base * m[13], sum);
        end
    endtask

    always @(posedge clk) begin
        // counts up to the cycle that showed the final store, as tb/tb_rv32.v
        if (done) begin
            show(0, 0);
            show(1, marked ? 1 : 0);
            $finish;
        end
        if (se) begin
            if (swe != 4'b0) begin
                if (sa == 32'h00010000) begin
                    done <= 1;
                    sum <= sw;
                end else if (sa == 32'h00010004) begin
                    if (marked) show(2, 1);
                    marked <= 1;
                    snap;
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
            c[0] = c[0] + 1;
            c[1] = c[1] + (ret & ~hold);
            c[2] = c[2] + (ie & ~hold);
            c[3] = c[3] + (se & (swe == 4'b0));
            c[4] = c[4] + (se & (swe != 4'b0));
            c[5] = c[5] + (dc.d_lookup & dc.hit);
            c[6] = c[6] + dc.d_miss;
            c[7] = c[7] + dc.pf_lookup;
            c[8] = c[8] + dc.pf_send;
            c[9] = c[9] + hold;
        end
        if (c[0] > `MAXCYC) begin
            $display("TIMEOUT cycles %0d instret %0d pc %08x", c[0], c[1], ia);
            $finish;
        end
    end
endmodule
