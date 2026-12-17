// SPDX-License-Identifier: Apache-2.0
// Router of one cell (cell v0.2; v0 in stage 3).
//
// Ports: 0 local (the cell's engine), 1 east, 2 west, 3 south, 4 north.
// One register stage per hop: each input has a two-entry FIFO, and an
// output is the crossbar itself, registered by the next router's input
// FIFO. XY routing (x first, then y); round-robin arbitration per output;
// valid/ready flow control on every port. An input FIFO is ready while it
// is not full, so ready never depends on the downstream ready.
//
// Flit, FW = 51 bits:
//   [31:0]  data
//   [35:32] task   task id in the destination cell
//   [40:36] dx     destination x
//   [45:41] dy     destination y
//   [46]    mcast  column multicast: while the flit travels along y in its
//                  destination column, every cell on the way (the first one
//                  included) whose region tag is the flit's also receives a
//                  copy on its local port. Other regions' cells only pass
//                  it on, so a region can be fed through another.
//   [50:47] tag    region of the sender (the host's flits: of the target)
// The router moves any flit; whether a token may be taken is the engine's
// check.
module cell_router #(
    parameter MY_X = 0,
    parameter MY_Y = 0,
    parameter FW = 51
) (
    input  wire          clk,
    input  wire          rst,
    input  wire [3:0]    own,      // this cell's region tag
    output wire          busy,     // a flit arriving or queued
    input  wire [4:0]    in_valid,
    input  wire [5*FW-1:0] in_flit,
    output wire [4:0]    in_ready,
    output wire [4:0]    out_valid,
    output wire [5*FW-1:0] out_flit,
    input  wire [4:0]    out_ready
);
    localparam L = 0, E = 1, WEST = 2, S = 3, N = 4;
    wire gclk;  // clock of every register here (see cell_cg at the end)

    wire [5*FW-1:0] head;
    wire [4:0]      hvalid;
    wire [4:0]      deq;      // input pops its head this cycle
    wire [4:0]      copied;   // input delivered its local multicast copy
    wire [24:0]     req;      // req[p*5 + o]: input p asks for output o
    wire [4:0]      is_copy;  // the current request is the local copy

    genvar p, o;
    generate
        for (p = 0; p < 5; p = p + 1) begin : inq
            reg [FW-1:0] e0, e1;
            reg [1:0]    n;
            reg          ldone;
            wire         enq = in_valid[p] & in_ready[p];
            wire [FW-1:0] din = in_flit[p*FW +: FW];

            assign in_ready[p] = (n != 2'd2);
            assign hvalid[p]   = (n != 2'd0);
            assign head[p*FW +: FW] = e0;

            always @(posedge gclk) begin
                if (rst) n <= 2'd0;
                else     n <= n + {1'b0, enq} - {1'b0, deq[p]};
            end
            always @(posedge gclk) begin
                case ({enq, deq[p]})
                    2'b01: e0 <= e1;
                    2'b10: if (n == 2'd0) e0 <= din; else e1 <= din;
                    2'b11: if (n == 2'd1) e0 <= din; else begin e0 <= e1; e1 <= din; end
                    default: ;
                endcase
            end
            always @(posedge gclk) begin
                if (rst | deq[p]) ldone <= 1'b0;
                else if (copied[p]) ldone <= 1'b1;
            end

            // Route the head flit.
            wire [4:0] dx = e0[40:36];
            wire [4:0] dy = e0[45:41];
            wire       mc = e0[46];
            wire [4:0] dir =
                (dx > MY_X) ? (5'b1 << E) :
                (dx < MY_X) ? (5'b1 << WEST) :
                (dy > MY_Y) ? (5'b1 << S) :
                (dy < MY_Y) ? (5'b1 << N) : (5'b1 << L);
            assign is_copy[p] = mc & (dx == MY_X) & (dy != MY_Y) & ~ldone
                              & (e0[FW-1 -: 4] == own);
            assign req[p*5 +: 5] = hvalid[p] ? (is_copy[p] ? (5'b1 << L) : dir) : 5'b0;
        end
    endgenerate

    // Round-robin pick among the requesting inputs, starting at ptr.
    function [4:0] rrpick(input [4:0] r, input [2:0] ptr);
        integer i;
        reg [2:0] k;
        reg found;
        begin
            rrpick = 5'b0;
            found  = 1'b0;
            for (i = 0; i < 5; i = i + 1) begin
                k = (ptr + i >= 5) ? ptr + i - 5 : ptr + i;
                if (!found && r[k]) begin
                    rrpick[k] = 1'b1;
                    found = 1'b1;
                end
            end
        end
    endfunction

    function [2:0] after(input [4:0] onehot);
        begin
            after = onehot[0] ? 3'd1 : onehot[1] ? 3'd2 : onehot[2] ? 3'd3 :
                    onehot[3] ? 3'd4 : 3'd0;
        end
    endfunction

    wire [24:0] gnt;  // gnt[o*5 + p]
    generate
        for (o = 0; o < 5; o = o + 1) begin : outp
            reg  [2:0] ptr;
            wire [4:0] r = {req[4*5+o], req[3*5+o], req[2*5+o], req[1*5+o], req[0*5+o]};
            wire [4:0] g = rrpick(r, ptr);
            wire       fire = (|g) & out_ready[o];
            assign gnt[o*5 +: 5] = g;
            assign out_valid[o] = |g;
            assign out_flit[o*FW +: FW] =
                  ({FW{g[0]}} & head[0*FW +: FW]) | ({FW{g[1]}} & head[1*FW +: FW])
                | ({FW{g[2]}} & head[2*FW +: FW]) | ({FW{g[3]}} & head[3*FW +: FW])
                | ({FW{g[4]}} & head[4*FW +: FW]);
            always @(posedge gclk) begin
                if (rst)       ptr <= 3'd0;
                else if (fire) ptr <= after(g);
            end
        end
    endgenerate

    generate
        for (p = 0; p < 5; p = p + 1) begin : done
            wire [4:0] won = {gnt[4*5+p], gnt[3*5+p], gnt[2*5+p], gnt[1*5+p], gnt[0*5+p]};
            wire       moved = |(won & out_ready);
            assign copied[p] = moved & is_copy[p];
            assign deq[p]    = moved & ~is_copy[p];
        end
    endgenerate

    // The router sleeps (no clock) while no flit is arriving or queued.
    assign busy = (|in_valid) | (|hvalid);
    cell_cg cg (.clk(clk), .en(rst | busy), .gclk(gclk));
endmodule
