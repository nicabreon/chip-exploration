// SPDX-License-Identifier: Apache-2.0
// rtl/ref/walker_cache.v: a line on its way from DRAM must not be kept when
// the walker writes to it meanwhile, since what arrives may be the contents
// from before the write. bench/kvmix.c does not show it (the DRAM model gives
// a read the data as of its completion, and behind tb/wk_bridge.v the stale
// line is seldom read again), so the order of events is forced here:
//   case 0  no write in between: the line is kept, the second read hits
//   case 1  a write to the line before its data arrive
//   case 2  a write to the line in the cycle its data arrive
// In cases 1 and 2 the second read must go to DRAM. Prints PASS or FAIL.
`timescale 1ns / 1ps
module tb_walker_cache;
    reg clk = 0, rst = 1;
    always #5 clk = ~clk;
    reg          w_req = 0, w_we = 0, d_rvalid = 0;
    reg  [31:0]  w_addr = 0;
    reg  [5:0]   w_id = 0, d_rid = 0;
    wire         w_rvalid, d_req, d_we;
    wire [5:0]   w_rid, d_id;
    wire [31:0]  d_addr;
    wire [511:0] w_rdata, d_wdata;
    wire [15:0]  d_wmask;
    walker_cache #(.LINES(4), .IW(2), .IDW(6)) wc (
        .clk(clk), .rst(rst), .inv(1'b0),
        .w_req(w_req), .w_ready(), .w_we(w_we), .w_nc(1'b0), .w_addr(w_addr),
        .w_wdata(512'd2), .w_wmask(16'd1), .w_id(w_id),
        .w_rvalid(w_rvalid), .w_rid(w_rid), .w_rdata(w_rdata),
        .d_req(d_req), .d_ready(1'b1), .d_nc(), .d_we(d_we), .d_addr(d_addr), .d_wdata(d_wdata), .d_wmask(d_wmask),
        .d_id(d_id), .d_rvalid(d_rvalid), .d_rid(d_rid), .d_rdata(512'd1)  // 1: before the write
    );
    integer k, i, asked, bad = 0;
    // inputs change after the clock edge
    task idle; begin w_req = 0; w_we = 0; d_rvalid = 0; end endtask
    task step; begin @(posedge clk); #1; idle; end endtask
    task read(input [5:0] id); begin w_req = 1; w_we = 0; w_id = id; end endtask
    task write; begin w_req = 1; w_we = 1; w_id = 0; end endtask
    initial begin
        for (k = 0; k < 3; k = k + 1) begin
            rst = 1; idle; step; step; rst = 0; step;
            w_addr = 32'h80000040 + (k << 6);
            read(6'd32); step; step; step;
            if (k == 1) begin write; step; step; end
            d_rvalid = 1; d_rid = 6'd32;
            if (k == 2) write;
            step; step;
            read(6'd33);
            asked = 0;
            for (i = 0; i < 6; i = i + 1) begin
                step;
                if (d_req && !d_we) asked = 1;
                if (w_rvalid && w_rid == 6'd33 && k > 0) $display("case %0d: old data %0d", k, w_rdata[31:0]);
            end
            if (asked != (k > 0)) begin
                bad = 1;
                $display("case %0d: second read %s", k, asked ? "went to DRAM" : "hit");
            end
        end
        $display("%s", bad ? "FAIL" : "PASS");
        $finish;
    end
endmodule
