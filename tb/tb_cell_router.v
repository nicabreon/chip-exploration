// SPDX-License-Identifier: Apache-2.0
// Drives one cell_router (the cell at x = 1, y = 1 of a 3 x 3 mesh) at 1 GHz
// for the energy count, and dumps its top-level nets. Defines: VCD (dump
// file), CYCLES (measured cycles), MODE, and GATE for the gate-level netlist
// (synthesised with these coordinates, so it has no parameters).
//
// MODE 0 through: a flit every cycle from west to east, random data.
// MODE 1 full:    a flit every cycle on every input, each to a different
//                 output (west->east, east->west, north->south,
//                 south->north, local->local): five hops per cycle.
// MODE 2 idle:    no flits.
// MODE 3 quarter: as through, but each cycle carries a flit with
//                 probability 1/4.
//
// Every flit leaving is folded into a checksum; RTL and netlist must agree.
`timescale 1ns / 1ps
module tb;
    localparam FW = 51;
    reg               clk = 1'b0, rst = 1'b1;
    reg  [4:0]        in_valid = 5'd0;
    reg  [5*FW-1:0]   in_flit = {5*FW{1'b0}};
    wire [4:0]        in_ready, out_valid;
    wire [5*FW-1:0]   out_flit;
    reg  [4:0]        out_ready = 5'b11111;
    reg  [5*FW-1:0]   sum = {5*FW{1'b0}};
    integer           i, p, flits = 0;
    reg               measuring = 1'b0;

`ifdef GATE
    cell_router dut (
`else
    cell_router #(.MY_X(1), .MY_Y(1), .FW(FW)) dut (
`endif
        .clk(clk), .rst(rst), .own(4'd1), .busy(),
        .in_valid(in_valid), .in_flit(in_flit), .in_ready(in_ready),
        .out_valid(out_valid), .out_flit(out_flit), .out_ready(out_ready));

    always #0.5 clk = ~clk;

    // header {mcast, dy, dx, task} for each input port: L, E, W, S, N
    function [14:0] header(input integer port);
        case (port)
            0: header = {1'b0, 5'd1, 5'd1, 4'd3};  // local -> local
            1: header = {1'b0, 5'd1, 5'd0, 4'd3};  // from east -> west
            2: header = {1'b0, 5'd1, 5'd2, 4'd3};  // from west -> east
            3: header = {1'b0, 5'd0, 5'd1, 4'd3};  // from south -> north
            default: header = {1'b0, 5'd2, 5'd1, 4'd3};  // from north -> south
        endcase
    endfunction

    function active(input integer port);
        case (`MODE)
            1: active = 1'b1;
            2: active = 1'b0;
            3: active = (port == 2) && ($unsigned($random) % 4 == 0);
            default: active = (port == 2);
        endcase
    endfunction

    // A new flit is offered once the previous one has been taken.
    reg [4:0] taken = 5'd0;
    always @(posedge clk) begin
        taken = in_valid & in_ready;
        for (p = 0; p < 5; p = p + 1) begin
            // (before reset the netlist's flip-flops hold their power-up
            // values, unlike the RTL's x)
            if (!rst && out_valid[p] && out_ready[p]) begin
                sum = {sum[5*FW-2:0], sum[5*FW-1]}
                    ^ ({{4*FW{1'b0}}, out_flit[p*FW +: FW]} << (p * 7));
                if (measuring) flits = flits + 1;
            end
        end
    end
    always @(negedge clk) begin
        if (!rst) begin
            for (p = 0; p < 5; p = p + 1) begin
                if (!in_valid[p] || taken[p]) begin
                    if (active(p)) begin
                        in_valid[p] = 1'b1;
                        in_flit[p*FW +: FW] = {4'd1, header(p), $random};
                    end else begin
                        in_valid[p] = 1'b0;
                    end
                end
            end
        end
    end

    initial begin
        repeat (4) @(negedge clk);
        rst = 1'b0;
        repeat (100) @(negedge clk);
        $dumpfile(`VCD);
        $dumpvars(1, dut);
        measuring = 1'b1;
        repeat (`CYCLES) @(negedge clk);
        $display("checksum %h flits %0d", sum, flits);
        $finish;
    end
endmodule
