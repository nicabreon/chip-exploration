// SPDX-License-Identifier: Apache-2.0
// The DRAM controller's request queue (docs/structured-memory.md): takes the
// one-cycle requests of the data cache (port a, ids 0-15) and of the walker
// (port b, ids from 16, "near") and gives the DRAM model one a cycle. A
// request goes straight through when nothing waits, so a system without
// walker traffic is timed as with the cache alone. Behavioural; part of the
// controller, priced with the DRAM.
// Port a writes whole lines. Port b may write too (the walker of system S2,
// which owns its table): b_wmask says which 32-bit words. IDW is the width of
// the ids (5 for S1, 6 for S2, whose walker uses ids 32-63).
// MQ limits the controller: while MQ requests are unfinished (waiting here, or
// taken by the DRAM model and their line not yet on the bus) port b is
// refused, b_ready low; b must then hold its request unchanged, which is
// checked. Port a is never refused: the core's cache has no way to wait, and at
// most its MSHRs (and the lines they evict) outstanding. So the walker sees the
// limit and gives way. MQ = 0: no limit, b_ready always high.
module mem_arb #(
    parameter IDW = 5,
    parameter MQ = 0
) (
    input  wire           clk,
    input  wire           a_req,
    input  wire           a_we,
    input  wire [31:0]    a_addr,
    input  wire [511:0]   a_wdata,
    input  wire [3:0]     a_id,
    input  wire           b_req,
    output wire           b_ready,
    input  wire           b_we,
    input  wire [31:0]    b_addr,
    input  wire [511:0]   b_wdata,
    input  wire [15:0]    b_wmask,
    input  wire [IDW-1:0] b_id,
    input  wire [31:0]    m_pend,      // requests unfinished in the DRAM model
    output reg            m_req,
    output reg            m_we,
    output reg            m_near,
    output reg  [31:0]    m_addr,
    output reg  [511:0]   m_wdata,
    output reg  [15:0]    m_wmask,
    output reg  [IDW-1:0] m_id
);
    localparam D = 64;
    reg           q_we [0:D-1], q_near [0:D-1];
    reg [31:0]    q_addr [0:D-1];
    reg [511:0]   q_wdata [0:D-1];
    reg [15:0]    q_wmask [0:D-1];
    reg [IDW-1:0] q_id [0:D-1];
    integer h = 0, t = 0;
    wire [IDW-1:0] a_idw = a_id;
    assign b_ready = MQ == 0 || m_pend + (t - h) < MQ;
    wire b_take = b_req && b_ready;
    integer refused = 0;               // cycles, counted for the testbench

    // a refused request must stay as it is
    reg                  r_v = 1'b0;
    reg [IDW+32+512+16:0] r_was;
    wire [IDW+32+512+16:0] r_is = {b_we, b_addr, b_wdata, b_wmask, b_id};
    always @(posedge clk) begin
        if (r_v && !(b_req && r_is === r_was)) begin
            $display("mem_arb: a refused request changed");
            $finish;
        end
        r_v <= b_req && !b_ready;
        r_was <= r_is;
        if (b_req && !b_ready) refused = refused + 1;
    end

    // what goes to DRAM this cycle: the oldest waiting, else a, else b
    always @(*) begin
        m_req = 1'b0;
        m_we = 1'b0;
        m_near = 1'b0;
        m_addr = 32'd0;
        m_wdata = 512'd0;
        m_wmask = 16'd0;
        m_id = {IDW{1'b0}};
        if (h != t) begin
            m_req = 1'b1;
            m_we = q_we[h % D];
            m_near = q_near[h % D];
            m_addr = q_addr[h % D];
            m_wdata = q_wdata[h % D];
            m_wmask = q_wmask[h % D];
            m_id = q_id[h % D];
        end else if (a_req) begin
            m_req = 1'b1;
            m_we = a_we;
            m_addr = a_addr;
            m_wdata = a_wdata;
            m_wmask = 16'hffff;
            m_id = a_idw;
        end else if (b_take) begin
            m_req = 1'b1;
            m_we = b_we;
            m_near = 1'b1;
            m_addr = b_addr;
            m_wdata = b_wdata;
            m_wmask = b_wmask;
            m_id = b_id;
        end
    end

    // everything not sent this cycle waits, in order (non-blocking, so that
    // the DRAM model samples this cycle's outputs at the same edge)
    integer n;
    always @(posedge clk) begin
        n = t;
        if (h != t) begin
            h <= h + 1;
            if (a_req) begin
                q_we[n % D] <= a_we; q_near[n % D] <= 1'b0; q_addr[n % D] <= a_addr;
                q_wdata[n % D] <= a_wdata; q_wmask[n % D] <= 16'hffff; q_id[n % D] <= a_idw;
                n = n + 1;
            end
            if (b_take) begin
                q_we[n % D] <= b_we; q_near[n % D] <= 1'b1; q_addr[n % D] <= b_addr;
                q_wdata[n % D] <= b_wdata; q_wmask[n % D] <= b_wmask; q_id[n % D] <= b_id;
                n = n + 1;
            end
        end else if (a_req && b_take) begin
            q_we[n % D] <= b_we; q_near[n % D] <= 1'b1; q_addr[n % D] <= b_addr;
            q_wdata[n % D] <= b_wdata; q_wmask[n % D] <= b_wmask; q_id[n % D] <= b_id;
            n = n + 1;
        end
        t <= n;
        if (t - h > D - 2) begin
            $display("mem_arb: queue overflow");
            $finish;
        end
    end
endmodule
