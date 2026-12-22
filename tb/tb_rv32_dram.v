// SPDX-License-Identifier: Apache-2.0
// Systems S0, S0+ and S1 of docs/structured-memory.md: the reference RV32I
// core (rtl/ref/rv32_core.v, unchanged) with the data cache rtl/ref/dcache.v
// in front of DRAM (tb/dram_model.v, behind the controller queue
// tb/mem_arb.v), and the walker rtl/ref/walker.v beside the controller. They
// differ only in the program: S0+ programs carry prefetch hints, S1
// programs hand their walks to the walker. While the cache waits for DRAM it stops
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
//   dram_reads dram_writes dram_acts dram_rowhits cfills wreads dstores
//   cleans checksum
// (cfills: lines the cache asked DRAM for; wreads: lines the walker asked
// for; dstores: cache lookups that were stores; cleans: lines the clean
// command read.)
// Energy runs (tools/measure-dram-energy.sh) swap one block for its ASAP7
// netlist: NET_DC (cache) or NET_WK (walker), or the core, which needs no
// define. The cache's own counters then read 0. VCD dumps the block VCD_SCOPE
// from mark number VCD_MARK (default 1) for VCD_LEN cycles (default 100000) or
// to the end, then prints "window cycles N".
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
`ifndef T_BUS
`define T_BUS 4
`endif
`ifndef T_RC
`define T_RC 45
`endif
`ifndef MSHRS
`define MSHRS 8
`endif
`ifndef MW
`define MW 3
`endif
`ifndef WCTX
`define WCTX 8
`endif
`ifndef WCW
`define WCW 3
`endif
`ifndef T_NEAR
`define T_NEAR 0
`endif
// lines of the walker's cache (rtl/ref/walker_cache.v), 0 = none; WCIW = log2
`ifndef WCACHE
`define WCACHE 0
`endif
`ifndef WCIW
`define WCIW 1
`endif
`ifndef VCD_MARK
`define VCD_MARK 1
`endif
`ifndef VCD_LEN
`define VCD_LEN 100000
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
    wire         creq, cwe, mreq, mwe, mnear, mrv;
    wire [3:0]   cid;
    wire [4:0]   mid, mrid;
    wire [31:0]  caddr, maddr;
    wire [511:0] cwd, mwd, mrd;
    wire         wreq, wwait;
    wire [31:0]  waddr, wrdata, s_rd;
    wire [4:0]   wid;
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
`ifdef NET_DC
    dcache dc (
`else
    dcache #(.MSHRS(`MSHRS), .MW(`MW)) dc (
`endif
        .clk(clk), .rst(rst),
        .c_en(de), .c_addr(da), .c_we(dwe), .c_wdata(dw), .c_rdata(dr), .c_hold(hold),
        .s_en(se), .s_addr(sa), .s_we(swe), .s_wdata(sw), .s_rdata(s_rd), .s_wait(wwait),
        .m_req(creq), .m_we(cwe), .m_addr(caddr), .m_wdata(cwd), .m_id(cid),
        .m_rvalid(mrv & ~mrid[4]), .m_rid(mrid[3:0]), .m_rdata(mrd)
    );
    // the walker of system S1, registers at 0x20000; idle unless a program
    // uses it
    wire w_sel = sa[31:16] == 16'h0002;
`ifdef NET_WK
    walker wk (
`else
    walker #(.C(`WCTX), .CW(`WCW)) wk (
`endif
        .clk(clk), .rst(rst),
        .mm_en(se & w_sel), .mm_we(swe != 4'b0), .mm_addr(sa[7:0]), .mm_wdata(sw),
        .mm_rdata(wrdata), .mm_wait(wwait),
        .d_req(wk_req), .d_addr(wk_addr), .d_id(wk_id),
        .d_rvalid(wk_rv), .d_rid(wk_rid), .d_rdata(wk_rd)
    );
    // the walker's own cache, if any, between it and the controller; dropped
    // when the core hands a table over (its cache clean, a store to 0x30000)
    wire         wk_req, wk_rv;
    wire [31:0]  wk_addr;
    wire [4:0]   wk_id, wk_rid;
    wire [511:0] wk_rd;
    wire         wc_inv = de && da == 32'h00030000 && dwe != 4'b0;
    generate if (`WCACHE > 0) begin : wcb
        walker_cache #(.LINES(`WCACHE), .IW(`WCIW)) wc (
            .clk(clk), .rst(rst), .inv(wc_inv),
            .w_req(wk_req), .w_addr(wk_addr), .w_id(wk_id),
            .w_rvalid(wk_rv), .w_rid(wk_rid), .w_rdata(wk_rd),
            .d_req(wreq), .d_addr(waddr), .d_id(wid),
            .d_rvalid(mrv), .d_rid(mrid), .d_rdata(mrd)
        );
        wire [31:0] hits, misses;
        assign hits = wc.hits;
        assign misses = wc.misses;
    end else begin : wcb
        wire [31:0] hits = 32'd0, misses = 32'd0;
        assign wreq = wk_req;
        assign waddr = wk_addr;
        assign wid = wk_id;
        assign wk_rv = mrv;
        assign wk_rid = mrid;
        assign wk_rd = mrd;
    end endgenerate
    reg  rd_w = 1'b0;
    always @(posedge clk) if (se && swe == 4'b0) rd_w <= w_sel;
    assign s_rd = rd_w ? wrdata : sr;
    // the controller is in reset with the rest: requests then are ignored (a
    // netlist's flip-flops power up at any value, so before the first reset
    // edge its outputs are arbitrary)
    mem_arb arb (
        .clk(clk),
        .a_req(creq & ~rst), .a_we(cwe), .a_addr(caddr), .a_wdata(cwd), .a_id(cid),
        .b_req(wreq & ~rst), .b_addr(waddr), .b_id(wid),
        .m_req(mreq), .m_we(mwe), .m_near(mnear), .m_addr(maddr), .m_wdata(mwd), .m_id(mid)
    );
    dram_model #(.T_HIT(`T_HIT), .T_MISS(`T_MISS), .T_NEAR(`T_NEAR),
                 .T_BUS(`T_BUS), .T_RC(`T_RC)) dram (
        .clk(clk), .m_req(mreq), .m_we(mwe), .m_near(mnear), .m_addr(maddr), .m_wdata(mwd),
        .m_id(mid), .m_rvalid(mrv), .m_rid(mrid), .m_rdata(mrd)
    );

    // counters: 0 cycles, 1 instret, 2 ireads, 3 sreads, 4 swrites, 5 dhits,
    // 6 dmisses, 7 pfs, 8 pfsent, 9 holds, 10 cfills, 11 wreads, 12 dstores,
    // 13 cleans; DRAM ones are read from the model
    integer c [0:13];
    integer m [0:17];
    integer i;
    reg done = 0, marked = 0;
    reg [31:0] sum;
    integer nmark = 0, wstart = -1, wcyc = 0;
    reg dumping = 0;
    initial begin
        for (i = 0; i < 16384; i = i + 1) mem[i] = 32'd0;
        for (i = 0; i < 14; i = i + 1) c[i] = 0;
        for (i = 0; i < 18; i = i + 1) m[i] = 0;
        $readmemh(`PROG, mem);
        repeat (3) @(posedge clk);
        rst <= 0;
    end

    always @(posedge gclk) if (ie) ir <= mem[ia[15:2]];

    task snap;
        begin
            for (i = 0; i < 10; i = i + 1) m[i] = c[i];
            m[10] = dram.reads; m[11] = dram.writes; m[12] = dram.acts; m[13] = dram.row_hits;
            for (i = 10; i < 14; i = i + 1) m[i + 4] = c[i];
        end
    endtask
    task show(input integer region, input integer base);
        begin
            if (region == 2) $write("phase ");
            else if (region) $write("region ");
            else $write("all ");
            $display("cycles %0d instret %0d ireads %0d sreads %0d swrites %0d dhits %0d dmisses %0d pfs %0d pfsent %0d holds %0d dram_reads %0d dram_writes %0d dram_acts %0d dram_rowhits %0d cfills %0d wreads %0d dstores %0d cleans %0d checksum %08x",
                     c[0] - base * m[0], c[1] - base * m[1], c[2] - base * m[2],
                     c[3] - base * m[3], c[4] - base * m[4], c[5] - base * m[5],
                     c[6] - base * m[6], c[7] - base * m[7], c[8] - base * m[8], c[9] - base * m[9],
                     dram.reads - base * m[10], dram.writes - base * m[11],
                     dram.acts - base * m[12], dram.row_hits - base * m[13],
                     c[10] - base * m[14], c[11] - base * m[15], c[12] - base * m[16],
                     c[13] - base * m[17], sum);
        end
    endtask

`ifdef VCD
    task window_end;
        begin
            $dumpoff;
            dumping = 0;
            $display("window cycles %0d", wcyc);
        end
    endtask
`endif

    always @(posedge clk) begin
        // counts up to the cycle that showed the final store, as tb/tb_rv32.v
        if (done) begin
`ifdef VCD
            if (dumping) window_end;
`endif
            show(0, 0);
            show(1, marked ? 1 : 0);
            if (`WCACHE > 0)
                $display("wcache lines %0d hits %0d misses %0d", `WCACHE,
                         wcb.hits, wcb.misses);
            $finish;
        end
`ifdef VCD
        if (dumping) begin
            wcyc = wcyc + 1;
            if (wcyc == `VCD_LEN) window_end;
        end
`endif
        if (se) begin
            if (swe != 4'b0) begin
                if (sa == 32'h00010000) begin
                    done <= 1;
                    sum <= sw;
                end else if (sa == 32'h00010004) begin
                    if (marked) show(2, 1);
                    marked <= 1;
                    snap;
                    nmark = nmark + 1;
`ifdef VCD
                    if (nmark == `VCD_MARK) begin
                        $dumpfile(`VCD);
                        $dumpvars(1, `VCD_SCOPE);
                        dumping = 1;
                    end
`endif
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
`ifndef NET_DC
            c[5] = c[5] + (dc.d_lookup & dc.hit);
            c[6] = c[6] + dc.d_miss;
            c[7] = c[7] + dc.pf_lookup;
            c[8] = c[8] + dc.pf_send;
            c[12] = c[12] + (dc.d_lookup & dc.is_st);
            c[13] = c[13] + dc.cl_rd;
`endif
            c[9] = c[9] + hold;
            c[10] = c[10] + (creq & ~cwe);
            c[11] = c[11] + wk_req;    // lines the walker asks for, hit or not
        end
        if (c[0] > `MAXCYC) begin
            $display("TIMEOUT cycles %0d instret %0d pc %08x", c[0], c[1], ia);
            $finish;
        end
    end
endmodule
