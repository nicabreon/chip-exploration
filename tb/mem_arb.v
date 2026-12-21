// SPDX-License-Identifier: Apache-2.0
// The DRAM controller's request queue (docs/structured-memory.md): takes the
// one-cycle requests of the data cache (port a, ids 0-15) and of the walker
// (port b, ids 16-31, "near") and gives the DRAM model one a cycle. A
// request goes straight through when nothing waits, so a system without
// walker traffic is timed as with the cache alone. Behavioural; part of the
// controller, priced with the DRAM.
module mem_arb (
    input  wire         clk,
    input  wire         a_req,
    input  wire         a_we,
    input  wire [31:0]  a_addr,
    input  wire [511:0] a_wdata,
    input  wire [3:0]   a_id,
    input  wire         b_req,
    input  wire [31:0]  b_addr,
    input  wire [4:0]   b_id,
    output reg          m_req,
    output reg          m_we,
    output reg          m_near,
    output reg  [31:0]  m_addr,
    output reg  [511:0] m_wdata,
    output reg  [4:0]   m_id
);
    localparam D = 64;
    reg         q_we [0:D-1], q_near [0:D-1];
    reg [31:0]  q_addr [0:D-1];
    reg [511:0] q_wdata [0:D-1];
    reg [4:0]   q_id [0:D-1];
    integer h = 0, t = 0;

    // what goes to DRAM this cycle: the oldest waiting, else a, else b
    always @(*) begin
        m_req = 1'b0;
        m_we = 1'b0;
        m_near = 1'b0;
        m_addr = 32'd0;
        m_wdata = 512'd0;
        m_id = 5'd0;
        if (h != t) begin
            m_req = 1'b1;
            m_we = q_we[h % D];
            m_near = q_near[h % D];
            m_addr = q_addr[h % D];
            m_wdata = q_wdata[h % D];
            m_id = q_id[h % D];
        end else if (a_req) begin
            m_req = 1'b1;
            m_we = a_we;
            m_addr = a_addr;
            m_wdata = a_wdata;
            m_id = {1'b0, a_id};
        end else if (b_req) begin
            m_req = 1'b1;
            m_near = 1'b1;
            m_addr = b_addr;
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
                q_wdata[n % D] <= a_wdata; q_id[n % D] <= {1'b0, a_id}; n = n + 1;
            end
            if (b_req) begin
                q_we[n % D] <= 1'b0; q_near[n % D] <= 1'b1; q_addr[n % D] <= b_addr;
                q_wdata[n % D] <= 512'd0; q_id[n % D] <= b_id; n = n + 1;
            end
        end else if (a_req && b_req) begin
            q_we[n % D] <= 1'b0; q_near[n % D] <= 1'b1; q_addr[n % D] <= b_addr;
            q_wdata[n % D] <= 512'd0; q_id[n % D] <= b_id; n = n + 1;
        end
        t <= n;
        if (t - h > D - 2) begin
            $display("mem_arb: queue overflow");
            $finish;
        end
    end
endmodule
