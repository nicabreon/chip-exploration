// SPDX-License-Identifier: Apache-2.0
// A small cache for the walker (rtl/ref/walker.v, system S1 of
// docs/structured-memory.md, step 8; and rtl/ref/kv_walker.v, system S2,
// step 9), between the walker and the DRAM controller's queue. Without it the
// walker reads every bucket and node from DRAM, about twice as many lines a
// GET as the core's cache lets through; at a high clock those reads are what
// limit it (step 7).
//
// - Direct-mapped, LINES lines of 64 bytes (a power of 2, at least 2).
// - A read that hits is answered from the cache: its line is read in the
//   cycle after the request and handed to the walker from a small queue in a
//   cycle when no line comes from DRAM for it, so at the earliest 2 cycles
//   after the request.
// - A read that misses goes to DRAM one cycle late (the tag check); its line
//   is passed on to the walker and written into the cache.
// - Writes (S2 only) go to DRAM one cycle late as well, in order with the
//   misses (write-through), and change the words they write in a cached
//   line. A line on its way from DRAM when a write to it passes is not kept:
//   it might lack that write.
// - w_nc marks a request that is not to be cached (S2's lists of operations
//   and results): a read neither looks nor is kept.
// - The controller may refuse (d_ready low): the request on its way to DRAM
//   stays, and the walker's next one waits (w_ready low), a hit too. S1's
//   walker cannot wait; its system ties d_ready high, and w_ready then is.
// - inv drops every line. In S1 the system pulses it when the core hands a
//   table over (the cache clean of tb/tb_rv32_dram.v), so lines of an old
//   table are not used; a line asked for before inv is passed on but not
//   kept. In S2 only the walker writes its table, so nothing goes stale.
// - The data array is read in the same cycle as a line may be written to it,
//   and must give the old contents then (read first), which a register
//   file or most SRAMs do; the tag check of that request was made against
//   the old line.
// Ids: the top bit (IDW - 1) marks the walker's own reads, the bits below it
// the slot (a context, in S2 also a reader of operations); at most one read a
// slot in flight, so the queue of hits never holds more than 2^(IDW - 1).
module walker_cache #(
    parameter LINES = 64,
    parameter IW = 6,              // log2(LINES)
    parameter IDW = 5              // 5: S1 (ids 16-31), 6: S2 (ids 32-63)
) (
    input  wire           clk,
    input  wire           rst,
    input  wire           inv,
    // from the walker
    input  wire           w_req,
    output wire           w_ready,
    input  wire           w_we,
    input  wire           w_nc,
    input  wire [31:0]    w_addr,
    input  wire [511:0]   w_wdata,
    input  wire [15:0]    w_wmask,
    input  wire [IDW-1:0] w_id,
    output wire           w_rvalid,
    output wire [IDW-1:0] w_rid,
    output wire [511:0]   w_rdata,
    // to the controller's queue, and the DRAM answers (all of them: the
    // core's cache shares the bus; walker ids have their top bit set)
    output reg            d_req,
    input  wire           d_ready,
    output reg            d_we,
    output reg            d_nc,
    output reg  [31:0]    d_addr,
    output reg  [511:0]   d_wdata,
    output reg  [15:0]    d_wmask,
    output reg  [IDW-1:0] d_id,
    input  wire           d_rvalid,
    input  wire [IDW-1:0] d_rid,
    input  wire [511:0]   d_rdata
);
    localparam TW = 26 - IW;
    localparam SW = IDW - 1;       // slot bits
    localparam NS = 1 << SW;       // slots
    reg [LINES-1:0] vld;
    reg [TW-1:0]    tg  [0:LINES-1];
    reg [511:0]     dat [0:LINES-1];

    // lookup
    assign        w_ready = !d_req || d_ready;
    wire          take = w_req && w_ready;
    wire          rd = take && !w_we;
    wire [IW-1:0] idx = w_addr[6 + IW - 1:6];
    wire [TW-1:0] tag = w_addr[31:6 + IW];
    wire          here = vld[idx] && tg[idx] == tag;
    wire          hit = rd && !w_nc && here;
    wire          wr = take && w_we;

    // lines asked of DRAM, by slot: where they go, and whether to keep them
    reg [31:0]    pa [0:NS-1];
    reg [NS-1:0]  pkeep;
    wire          d_mine = d_rvalid && d_rid[IDW-1];
    wire [SW-1:0] dc = d_rid[SW-1:0];
    wire [IW-1:0] f_idx = pa[dc][6 + IW - 1:6];
    // a line from DRAM is kept unless a write to it passes now
    wire          f_keep = d_mine && pkeep[dc] && !(wr && w_addr[31:6] == pa[dc][31:6]);

    // hits: read stage, then a queue
    reg           hs_v;
    reg [IDW-1:0] hs_id;
    reg [511:0]   hs_data;
    reg [IDW-1:0] q_id   [0:NS-1];
    reg [511:0]   q_data [0:NS-1];
    reg [SW:0]    qh, qt;
    wire          q_any = qh != qt;
    wire          q_pop = q_any && !d_mine;
    assign w_rvalid = d_mine || q_any;
    assign w_rid = d_mine ? d_rid : q_id[qh[SW-1:0]];
    assign w_rdata = d_mine ? d_rdata : q_data[qh[SW-1:0]];

    integer hits = 0, misses = 0;   // counted for the testbench
    integer s, b;
    always @(posedge clk) begin
        if (rst) begin
            vld <= {LINES{1'b0}};
            pkeep <= {NS{1'b0}};
            d_req <= 1'b0;
            hs_v <= 1'b0;
            qh <= 0;
            qt <= 0;
        end else begin
            // a miss or a write goes on to DRAM one cycle late
            if (w_ready) begin
                d_req <= w_req && !hit;
                d_we <= w_we;
                d_nc <= w_nc;
                d_addr <= w_addr;
                d_wdata <= w_wdata;
                d_wmask <= w_wmask;
                d_id <= w_id;
            end
            if (rd && !hit) begin
                pa[w_id[SW-1:0]] <= w_addr;
                pkeep[w_id[SW-1:0]] <= !w_nc;
                if (!w_nc) misses = misses + 1;
            end
            // a hit: read its line (the old contents if it is written now)
            hs_v <= hit;
            hs_id <= w_id;
            hs_data <= dat[idx];
            if (hit) hits = hits + 1;
            if (hs_v) begin
                q_id[qt[SW-1:0]] <= hs_id;
                q_data[qt[SW-1:0]] <= hs_data;
                qt <= qt + 1'b1;
            end
            if (q_pop) qh <= qh + 1'b1;
            // a line from DRAM for the walker: keep it
            if (f_keep) begin
                vld[f_idx] <= 1'b1;
                tg[f_idx] <= pa[dc][31:6 + IW];
                dat[f_idx] <= d_rdata;
            end
            // a write: change the cached words, drop lines on their way
            if (wr) begin
                // (unless a line from DRAM takes its place now)
                if (here && !(f_keep && f_idx == idx))
                    for (b = 0; b < 16; b = b + 1)
                        if (w_wmask[b]) dat[idx][b * 32 +: 32] <= w_wdata[b * 32 +: 32];
                for (s = 0; s < NS; s = s + 1)
                    if (pa[s][31:6] == w_addr[31:6]) pkeep[s] <= 1'b0;
            end
            if (inv) begin
                vld <= {LINES{1'b0}};
                pkeep <= {NS{1'b0}};
            end
        end
    end
endmodule
