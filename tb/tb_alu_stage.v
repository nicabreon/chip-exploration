// SPDX-License-Identifier: Apache-2.0
// Feeds rtl/ref/alu_stage.v one operation a cycle: random functions and
// random 32-bit operands, which toggle more than a program's data, so the
// energy is an upper bound for the ALU's share. Prints: cycles checksum.
`timescale 1ns / 1ps
`ifndef N
`define N 4000
`endif
module tb_alu_stage;
    reg clk = 0;
    always #5 clk = ~clk;
    reg  [3:0]  fn;
    reg  [31:0] a, b;
    wire [31:0] y;
    alu_stage dut (.clk(clk), .fn_in(fn), .a_in(a), .b_in(b), .y(y));
    integer i, seed = 1;
    reg [31:0] sum = 0;
    initial begin
        fn = 0; a = 0; b = 0;
        repeat (2) @(posedge clk);
`ifdef VCD
        $dumpfile(`VCD);
        $dumpvars(0, dut);
`endif
        for (i = 0; i < `N; i = i + 1) begin
            @(negedge clk);
            fn = $random(seed);
            a = $random(seed);
            b = $random(seed);
            sum = {sum[26:0], sum[31:27]} ^ y;
        end
        repeat (3) @(negedge clk) sum = {sum[26:0], sum[31:27]} ^ y;
        $display("cycles %0d checksum %08x", `N, sum);
        $finish;
    end
endmodule
