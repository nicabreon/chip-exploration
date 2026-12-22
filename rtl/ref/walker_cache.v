// SPDX-License-Identifier: Apache-2.0
// A small read-only cache for the walker (rtl/ref/walker.v, system S1 of
// docs/structured-memory.md, step 8), between the walker and the DRAM
// controller's queue. Without it the walker reads every bucket and node from
// DRAM, about twice as many lines a GET as the core's cache lets through;
// at a high clock those reads are what limit it (step 7).
//
// - Direct-mapped, LINES lines of 64 bytes (a power of 2, at least 2).
// - A request that hits is answered from the cache: its line is read in the
//   cycle after the request and handed to the walker from a small queue in a
//   cycle when no line comes from DRAM for it, so at the earliest 2 cycles
//   after the request.
// - A request that misses goes to DRAM one cycle late (the tag check); its
//   line is passed on to the walker and written into the cache.
// - inv drops every line. The system pulses it when the core hands a table
//   over (the cache clean of tb/tb_rv32_dram.v), so lines of an old table are
//   not used; a line asked for before inv is passed on but not kept.
// - The data array is read in the same cycle as a line may be written to it,
//   and must give the old contents then (read first), which a register
//   file or most SRAMs do; the tag check of that request was made against
//   the old line.
// Walker request ids are 16 + context, at most one request a context in
// flight, so the queue of hits never holds more than 16.
module walker_cache #(
    parameter LINES = 64,
    parameter IW = 6               // log2(LINES)
) (
    input  wire         clk,
    input  wire         rst,
    input  wire         inv,
    // from the walker
    input  wire         w_req,
    input  wire [31:0]  w_addr,
    input  wire [4:0]   w_id,
    output wire         w_rvalid,
    output wire [4:0]   w_rid,
    output wire [511:0] w_rdata,
    // to the controller's queue, and the DRAM answers (all of them: the
    // core's cache shares the bus; walker ids have bit 4 set)
    output reg          d_req,
    output reg  [31:0]  d_addr,
    output reg  [4:0]   d_id,
    input  wire         d_rvalid,
    input  wire [4:0]   d_rid,
    input  wire [511:0] d_rdata
);
    localparam TW = 26 - IW;
    reg [LINES-1:0] vld;
    reg [TW-1:0]    tg  [0:LINES-1];
    reg [511:0]     dat [0:LINES-1];

    // lookup
    wire [IW-1:0] idx = w_addr[6 + IW - 1:6];
    wire [TW-1:0] tag = w_addr[31:6 + IW];
    wire          hit = w_req && vld[idx] && tg[idx] == tag;

    // lines asked of DRAM, by context: where they go, and whether to keep them
    reg [31:0]    pa [0:15];
    reg [15:0]    pkeep;
    wire          d_mine = d_rvalid && d_rid[4];
    wire [3:0]    dc = d_rid[3:0];
    wire [IW-1:0] f_idx = pa[dc][6 + IW - 1:6];

    // hits: read stage, then a queue of up to 16
    reg           hs_v;
    reg  [4:0]    hs_id;
    reg  [511:0]  hs_data;
    reg  [4:0]    q_id   [0:15];
    reg  [511:0]  q_data [0:15];
    reg  [4:0]    qh, qt;
    wire          q_any = qh != qt;
    wire          q_pop = q_any && !d_mine;
    assign w_rvalid = d_mine || q_any;
    assign w_rid = d_mine ? d_rid : q_id[qh[3:0]];
    assign w_rdata = d_mine ? d_rdata : q_data[qh[3:0]];

    integer hits = 0, misses = 0;   // counted for the testbench
    always @(posedge clk) begin
        if (rst) begin
            vld <= {LINES{1'b0}};
            pkeep <= 16'd0;
            d_req <= 1'b0;
            hs_v <= 1'b0;
            qh <= 5'd0;
            qt <= 5'd0;
        end else begin
            // a miss goes on to DRAM one cycle late
            d_req <= w_req && !hit;
            d_addr <= w_addr;
            d_id <= w_id;
            if (w_req && !hit) begin
                pa[w_id[3:0]] <= w_addr;
                pkeep[w_id[3:0]] <= 1'b1;
                misses = misses + 1;
            end
            // a hit: read its line (the old contents if it is written now)
            hs_v <= hit;
            hs_id <= w_id;
            hs_data <= dat[idx];
            if (hit) hits = hits + 1;
            if (hs_v) begin
                q_id[qt[3:0]] <= hs_id;
                q_data[qt[3:0]] <= hs_data;
                qt <= qt + 5'd1;
            end
            if (q_pop) qh <= qh + 5'd1;
            // a line from DRAM for the walker: keep it
            if (d_mine && pkeep[dc]) begin
                vld[f_idx] <= 1'b1;
                tg[f_idx] <= pa[dc][31:6 + IW];
                dat[f_idx] <= d_rdata;
            end
            if (inv) begin
                vld <= {LINES{1'b0}};
                pkeep <= 16'd0;
            end
        end
    end
endmodule
