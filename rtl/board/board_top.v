// SPDX-License-Identifier: Apache-2.0
// Top level for the Nexys Video (stage 4, docs/cell-board.md): the board runner
// on a P x P cell mesh, a status line on the USB-UART and status LEDs.
//
// Clock: the 100 MHz oscillator through an MMCM, VCO 1000 MHz divided by
// CLK_DIV (20: 50 MHz, 25: 40 MHz); the UART divider follows it. In simulation (SYNTHESIS not defined) the
// oscillator drives the logic directly.
// Reset: CPU RESET (active low) or the centre button restarts everything.
//
// Status line, every REPORT_CYCLES cycles, 115200 baud 8N1, all numbers
// hexadecimal (8 digits):
//   p= runs= fail= errs= cycl= outs= xout= link= xlnk= macs= xmac=
// runs/fail count runs since reset; errs, cycl, outs, link and macs are
// from the last run; xout, xlnk and xmac are what the simulator expects.
// LEDs: 0 heartbeat, 1 all runs passed, 2 a run failed, 3 a run is in
// progress, 7..4 bits 19..16 of the run count.
//
// With KERNEL defined (stage 5, docs/kernel.md) the runner is board_kernel
// and the line is
//   LK p= runs= fail= errs= cycl= outs= xout= deny= xden= macs= xmac=
//      stop= xstp= scrb=
// with denied tokens, cells stopped by their budget and the cycles of the
// last scrub; cycl counts the whole script.
`include "params.vh"
module board_top #(
    parameter P = `P,
    parameter CLK_DIV = 20,
    // clock cycles per UART bit at 115200 baud (434 at 50 MHz, 347 at 40 MHz)
    parameter BAUD_DIV = (1000000000 / CLK_DIV + 57600) / 115200,
    parameter REPORT_CYCLES = 24'd16000000
) (
    input  wire       clk100,
    input  wire       cpu_resetn,
    input  wire       btnc,
    output wire [7:0] led,
    output wire       uart_rx_out
);
    // ---- clock ----------------------------------------------------------
    wire clk, locked;
`ifdef SYNTHESIS
    wire clk_mmcm, clk_fb;
    MMCME2_BASE #(
        .CLKIN1_PERIOD(10.0),
        .CLKFBOUT_MULT_F(10.0),
        .DIVCLK_DIVIDE(1),
        .CLKOUT0_DIVIDE_F(CLK_DIV)
    ) mmcm (
        .CLKIN1(clk100), .CLKFBIN(clk_fb), .CLKFBOUT(clk_fb),
        .CLKOUT0(clk_mmcm), .LOCKED(locked), .PWRDWN(1'b0), .RST(1'b0),
        .CLKFBOUTB(), .CLKOUT0B(), .CLKOUT1(), .CLKOUT1B(), .CLKOUT2(), .CLKOUT2B(),
        .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6()
    );
    BUFG bufg (.I(clk_mmcm), .O(clk));
`else
    assign clk = clk100;
    assign locked = 1'b1;
`endif

    // ---- reset: asynchronous request, synchronous release ------------
    wire rst_req = !cpu_resetn || btnc || !locked;
    reg [3:0] rst_sync = 4'hf;
    always @(posedge clk or posedge rst_req)
        if (rst_req) rst_sync <= 4'hf;
        else         rst_sync <= {rst_sync[2:0], 1'b0};
    wire rst = rst_sync[3];

    // ---- runner -------------------------------------------------------
    wire [31:0] runs, fails, cycles, outputs, errors, macs;
    wire        running;
`ifdef KERNEL
    wire [31:0] denied, stopped, scrub;
    board_kernel #(.P(P)) runner (
        .clk(clk), .rst(rst), .runs(runs), .fails(fails), .last_cycles(cycles),
        .last_outputs(outputs), .last_errors(errors), .last_denied(denied),
        .last_macs(macs), .last_stopped(stopped), .last_scrub(scrub), .running(running));
    localparam NF = 14;
    localparam [8*6*NF-1:0] LABELS =
        "LK  p= runs= fail= errs= cycl= outs= xout= deny= xden= macs= xmac= stop= xstp= scrb=";
`else
    wire [31:0] links;
    board_runner #(.P(P)) runner (
        .clk(clk), .rst(rst), .runs(runs), .fails(fails), .last_cycles(cycles),
        .last_outputs(outputs), .last_errors(errors), .last_links(links),
        .last_macs(macs), .running(running));
    localparam NF = 11;
    localparam [8*6*NF-1:0] LABELS =
        "LS  p= runs= fail= errs= cycl= outs= xout= link= xlnk= macs= xmac=";
`endif

    // ---- status line ----------------------------------------------------
    // NF fields of 14 characters (6 of label, 8 hex digits), then CR LF.
    localparam LEN = NF * 14 + 2;
    reg [31:0] snap [0:NF-1];
    reg [23:0] tick = 24'd0;
    reg [7:0]  pos = 8'd0;
    reg        sending = 1'b0;
    wire       tx_ready;

    function [7:0] hex(input [3:0] v);
        hex = (v < 10) ? 8'd48 + v : 8'd87 + v;  // '0'.. '9', 'a'..'f'
    endfunction

    reg [7:0] ch;
    reg [3:0] f, at;
    always @* begin
        f  = pos / 14;
        at = pos % 14;
        if (pos == LEN - 2)      ch = 8'd13;
        else if (pos == LEN - 1) ch = 8'd10;
        else if (at < 6)         ch = LABELS[8*(6*NF - 1 - (6*f + at)) +: 8];
        else                     ch = hex(snap[f][4*(13 - at) +: 4]);
    end

    always @(posedge clk) begin
        if (rst) begin
            tick    <= 24'd0;
            sending <= 1'b0;
            pos     <= 8'd0;
        end else if (!sending) begin
            tick <= tick + 24'd1;
            if (tick == REPORT_CYCLES - 1) begin
                tick    <= 24'd0;
                sending <= 1'b1;
                pos     <= 8'd0;
                snap[0] <= P;       snap[1] <= runs;    snap[2] <= fails;
                snap[3] <= errors;  snap[4] <= cycles;  snap[5] <= outputs;
                snap[6] <= `NEXP;
`ifdef KERNEL
                snap[7] <= denied;  snap[8] <= `DENIED;
                snap[9] <= macs;    snap[10] <= `MACS;
                snap[11] <= stopped; snap[12] <= `STOPPED; snap[13] <= scrub;
`else
                snap[7] <= links;   snap[8] <= `LINK_FLITS;
                snap[9] <= macs;    snap[10] <= `MACS;
`endif
            end
        end else if (tx_ready) begin
            if (pos == LEN - 1) sending <= 1'b0;
            pos <= pos + 8'd1;
        end
    end

    uart_tx #(.DIV(BAUD_DIV)) uart (
        .clk(clk), .rst(rst), .valid(sending && tx_ready), .data(ch),
        .ready(tx_ready), .tx(uart_rx_out));

    // ---- LEDs -----------------------------------------------------------
    reg [25:0] beat = 26'd0;
    always @(posedge clk) beat <= beat + 26'd1;
    assign led = {runs[19:16], running, fails != 0, runs != 0 && fails == 0, beat[25]};
endmodule
