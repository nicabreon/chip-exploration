// SPDX-License-Identifier: Apache-2.0
// Drives the gate-level router5 with random flits and random routes at
// 1 GHz and dumps its top-level nets for the energy count. Defines:
// NET (module name), VCD (dump file), CYCLES (measured cycles).
//
// The output checksum starts after 10 cycles, once every register holds a
// flit rather than its power-up value (the gate-level flip-flops start from
// a different value than the RTL).
`timescale 1ns / 1ps
module tb;
    reg          clk = 1'b0;
    reg  [179:0] in_flat = 180'd0;
    reg  [14:0]  sel_flat = 15'd0;
    wire [179:0] out_flat;
    integer i, o;
    reg          armed = 1'b0;
    reg  [179:0] sum = 180'd0;  // checksum of the outputs: RTL and netlist must agree

    `NET dut (.clk(clk), .in_flat(in_flat), .sel_flat(sel_flat), .out_flat(out_flat));

    always #0.5 clk = ~clk;
    always @(posedge clk) if (armed) sum <= {sum[178:0], sum[179]} ^ out_flat;

    task randomize;
        begin
            in_flat = {$random, $random, $random, $random, $random, $random};
            for (o = 0; o < 5; o = o + 1)
                sel_flat[3*o +: 3] = $unsigned($random) % 5;
        end
    endtask

    initial begin
        for (i = 0; i < 100; i = i + 1) @(negedge clk) begin
            randomize;
            armed = (i >= 10);
        end
        $dumpfile(`VCD);
        $dumpvars(1, dut);
        for (i = 0; i < `CYCLES; i = i + 1) @(negedge clk) randomize;
        $display("checksum %h", sum);
        $finish;
    end
endmodule
