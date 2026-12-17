// SPDX-License-Identifier: Apache-2.0
// Runs board_top in simulation with a fast UART, decodes the status lines
// it sends and checks that at least RUNS runs have passed. Needs the image
// of `lautan-sim rtl-layer` (params.vh on the include path, hex files in the
// working directory).
`timescale 1ns / 1ps
module tb;
    localparam DIV = 8;
    reg  clk = 1'b0, resetn = 1'b0;
    wire [7:0] led;
    wire tx;
    always #5 clk = ~clk;

    board_top #(.BAUD_DIV(DIV), .REPORT_CYCLES(24'd4000)) dut (
        .clk100(clk), .cpu_resetn(resetn), .btnc(1'b0), .led(led), .uart_rx_out(tx));

    // UART receiver: sample in the middle of each bit.
    reg [8*200-1:0] line = 0;
    integer nchars = 0, lines = 0, b, seen;
    reg [7:0] byte;
    always begin
        @(negedge tx);
        repeat (DIV / 2) @(posedge clk);
        for (b = 0; b < 8; b = b + 1) begin
            repeat (DIV) @(posedge clk);
            byte[b] = tx;
        end
        repeat (DIV) @(posedge clk);
        if (byte == 8'd10) begin
            $display("%0s", line);  // the leading zero bytes print as nothing
            lines = lines + 1;
            nchars = 0;
            line = 0;
        end else if (byte != 8'd13) begin
            line = {line[8*199-1:0], byte};
            nchars = nchars + 1;
        end
    end

    initial begin
        repeat (10) @(posedge clk);
        resetn = 1'b1;
        wait (dut.runs >= `RUNS);
        wait (lines >= 1 && dut.runs >= `RUNS);
        @(posedge clk);
        // Wait for two more lines, so the last one starts after these runs
        // and reports them. (`seen`, not `b`: the receiver loops on b.)
        seen = lines;
        wait (lines > seen + 1);
        $display("BOARD %s runs=%0d fails=%0d led=%b", (dut.fails == 0) ? "PASS" : "FAIL",
                 dut.runs, dut.fails, led);
        $finish;
    end
endmodule
