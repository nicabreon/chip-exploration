// SPDX-License-Identifier: Apache-2.0
// Drives one cell_engine at 1 GHz for the energy count and dumps its
// top-level nets. The SRAM is modelled here (its energy comes from CACTI,
// docs/sram-energy.md). Defines: VCD (dump file), MODE.
//
// MODE 0 macv: task 0 is a MACV with n = 16 accumulators and 4 lanes, so
//              each token triggers 64 multiply-accumulates; TOKENS random
//              tokens wait at the input. Task 0 then signals task 8, a SEND
//              of the 16 sums to the host port.
// MODE 1 idle: the same configuration and no tokens, for IDLE cycles.
//
// The measurement runs from the first token to the last result, and the
// testbench prints its cycles, MACs, SRAM reads and a checksum of the
// results; RTL and netlist must agree.
// LANES: the engine's MAC lanes (default 1); the checksum must not depend
// on it.
`timescale 1ns / 1ps
`ifndef LANES
`define LANES 1
`endif
module tb;
    localparam FW = 51;
    reg           clk = 1'b0, rst = 1'b1;
    reg           tin_valid = 1'b0;
    reg  [FW-1:0] tin_flit = {FW{1'b0}};
    wire          tin_ready, tout_valid, hout_valid, sram_re, ev_mac, ev_add;
    wire [FW-1:0] tout_flit;
    wire [3:0]    hout_task, hout_index;
    wire [31:0]   hout_data;
    reg           cfg_we = 1'b0;
    reg  [5:0]    cfg_addr = 6'd0;
    reg  [31:0]   cfg_wdata = 32'd0;
    wire [9:0]    sram_raddr;
    reg  [127:0]  sram_rdata = 128'd0;
    reg  [127:0]  mem [0:1023];

`ifdef GATE
    cell_engine dut (  // the netlist has L baked in
`else
    cell_engine #(.L(`LANES)) dut (
`endif
        .clk(clk), .rst(rst),
        .tin_valid(tin_valid), .tin_flit(tin_flit), .tin_ready(tin_ready),
        .tout_valid(tout_valid), .tout_flit(tout_flit), .tout_ready(1'b1),
        .hout_valid(hout_valid), .hout_task(hout_task), .hout_index(hout_index),
        .hout_data(hout_data),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .sram_re(sram_re), .sram_raddr(sram_raddr), .sram_rdata(sram_rdata),
        .ev_mac(ev_mac), .ev_add(ev_add));

    always #0.5 clk = ~clk;
    always @(posedge clk) if (sram_re) sram_rdata <= mem[sram_raddr];

    integer i, sent = 0, sent_prev = 0, results = 0, macs = 0, reads = 0, cycles = 0;
    reg measuring = 1'b0;
    reg [31:0] sum = 32'd0;

    task cfg(input [5:0] a, input [31:0] d);
        begin
            @(negedge clk);
            cfg_we = 1'b1; cfg_addr = a; cfg_wdata = d;
            @(negedge clk);
            cfg_we = 1'b0;
        end
    endtask

    // word 0: kind | n<<2 | lanes<<7 | acc_base<<10 | count<<14 | next<<26 | next_en<<30
    // word 1: sram_base | dx<<14 | dy<<19 | dtask<<24 | mcast<<28 | clear<<29
    initial begin
        for (i = 0; i < 1024; i = i + 1)
            mem[i] = {$random, $random, $random, $random};
        repeat (4) @(negedge clk);
        rst = 1'b0;
        cfg(6'h20, 32'd1);  // region tag 1; the tokens carry it
        cfg(6'd0, 32'd1 | 32'd16 << 2 | 32'd4 << 7 | 32'd0 << 10 | `TOKENS << 14
                 | 32'd8 << 26 | 32'd1 << 30);
        cfg(6'd1, 32'd0);
        cfg(6'd16, 32'd3 | 32'd16 << 2 | 32'd1 << 7 | 32'd0 << 10 | 32'd1 << 14);
        cfg(6'd17, 32'd15 << 24 | 32'd1 << 29);
        repeat (10) @(negedge clk);
        $dumpfile(`VCD);
        $dumpvars(1, dut);
        measuring = 1'b1;
        if (`MODE == 1) begin
            repeat (`IDLE) @(negedge clk);
            measuring = 1'b0;
            $display("cycles %0d macs %0d reads %0d results %0d checksum %h",
                     cycles, macs, reads, results, sum);
            $finish;
        end
    end

    // Tokens: offered from the start of the measurement until TOKENS taken.
    always @(posedge clk) begin
        if (tin_valid && tin_ready) sent = sent + 1;
    end
    always @(negedge clk) begin
        if (measuring && `MODE == 0) begin
            if (!tin_valid || (sent_prev != sent)) begin
                tin_valid = (sent < `TOKENS);
                tin_flit  = {4'd1, 1'b0, 5'd0, 5'd0, 4'd0, $random};
            end
            sent_prev = sent;
        end
    end

    always @(posedge clk) begin
        if (measuring) begin
            cycles = cycles + 1;
            macs = macs + ev_mac * `LANES;
            reads = reads + sram_re;
        end
        if (!rst && hout_valid) begin
            sum = {sum[30:0], sum[31]} ^ hout_data ^ {hout_task, hout_index, 24'd0};
            results = results + 1;
            if (results == 16 && `MODE == 0) begin
                $display("cycles %0d macs %0d reads %0d results %0d checksum %h",
                         cycles, macs, reads, results, sum);
                $finish;
            end
        end
    end
endmodule
