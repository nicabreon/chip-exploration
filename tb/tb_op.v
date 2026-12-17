// SPDX-License-Identifier: Apache-2.0
// Drives a gate-level arithmetic unit (add32, mac8, mac32) with random
// operands at 1 GHz and dumps its top-level nets for the energy count.
// Defines: NET (module name), VCD (dump file), CYCLES (measured cycles).
//
// The accumulator is cleared for the first 4 cycles; the output checksum
// starts after 10 cycles, once every register holds data rather than its
// power-up value (the gate-level flip-flops start from a different value
// than the RTL, since ASAP7 flip-flops only have an inverted output).
`timescale 1ns / 1ps
module tb;
    reg         clk = 1'b0;
    reg         rst = 1'b1;
    reg  [31:0] a = 32'd0;
    reg  [31:0] b = 32'd0;
    wire [31:0] y;
    integer i;
    reg         armed = 1'b0;
    reg  [31:0] sum = 32'd0;  // checksum of the outputs: RTL and netlist must agree

    `NET dut (.clk(clk), .rst(rst), .a(a), .b(b), .y(y));

    always #0.5 clk = ~clk;
    always @(posedge clk) if (armed) sum <= {sum[30:0], sum[31]} ^ y;

    initial begin
        for (i = 0; i < 100; i = i + 1) @(negedge clk) begin
            a = $random;
            b = $random;
            rst = (i < 4);
            armed = (i >= 10);
        end
        $dumpfile(`VCD);
        $dumpvars(1, dut);
        for (i = 0; i < `CYCLES; i = i + 1) @(negedge clk) begin a = $random; b = $random; end
        $display("checksum %h", sum);
        $finish;
    end
endmodule
