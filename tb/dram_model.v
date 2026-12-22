// SPDX-License-Identifier: Apache-2.0
// Behavioural DRAM behind one controller, one 64-byte line per request
// (docs/structured-memory.md). Not synthesised: its energy is priced per event
// (row activation, line read, line write) from the counters it keeps.
//
// - Address map: line column addr[12:6] (8 KiB rows), bank addr[15:13]
//   (8 banks), row addr[29:16]; bit 30 is ignored (the cache's prefetch
//   alias), bit 31 selects DRAM. Open-page policy: a request to the open row
//   of its bank is a row hit, otherwise the bank is precharged and the new
//   row activated.
// - Latency in clock cycles from the request to the data, end to end
//   (controller, PHY, device), when nothing else is in the way: T_HIT for a
//   row hit, T_MISS for a row miss. At 1 GHz the defaults are 60 ns and
//   100 ns, the usual loaded figures of a DDR4 system.
// - Many requests may be outstanding (each read carries an id, returned with
//   its data). A bank is busy for T_RC cycles after an activation and T_BUS
//   after a row hit; a later request to a busy bank starts when it is free.
//   The data bus carries one line per T_BUS cycles (64 B / 4 ns = 16 GB/s at
//   1 GHz, one DDR4-2133 channel); data waits for a free bus slot. Reads may
//   so complete out of order.
// - Writes are posted: taken at once, no response; they occupy their bank
//   and a bus slot like a read, and change the bank's open row. m_wmask
//   says which 32-bit words of the line are written (a DRAM write with data
//   mask; the cache always writes all 16).
// - A read's data are taken from the array when it completes, so a read
//   sees every write that was issued before its data come back. Units that
//   need the older contents must not issue the write until then.
// - With one request at a time this is the same as a fixed T_HIT / T_MISS.
// - A request with m_near set comes from a unit beside the controller (the
//   walker of system S1) rather than through the cache: its latency is
//   T_NEAR cycles shorter. The default 0 gives it no such advantage.
// - m_pend: requests taken whose line has not been on the bus yet, reads and
//   writes. The model itself takes any number; tb/mem_arb.v uses the count to
//   be a controller of finite size.
module dram_model #(
    parameter LINES = 32768,       // 2 MiB
    parameter LW = 15,             // log2(LINES)
    parameter T_HIT = 60,
    parameter T_MISS = 100,
    parameter T_NEAR = 0,
    parameter T_BUS = 4,
    parameter T_RC = 45,
    parameter IDW = 5,
    parameter MAXQ = 64,
    // cycles of bus schedule kept ahead; grows with T_BUS, so a slower bus
    // (a faster core, tools/sweep-ghz.sh) does not run past it, and holds the
    // backlog of posted writes when S2 builds its table at 4 GHz. Only room
    // to book slots: the timing does not depend on it.
    parameter RING = 4096 * T_BUS
) (
    input  wire           clk,
    input  wire           m_req,
    input  wire           m_we,
    input  wire           m_near,
    input  wire [31:0]    m_addr,
    input  wire [511:0]   m_wdata,
    input  wire [15:0]    m_wmask,
    input  wire [IDW-1:0] m_id,
    output reg  [31:0]    m_pend,
    output reg            m_rvalid,
    output reg  [IDW-1:0] m_rid,
    output reg  [511:0]   m_rdata
);
    reg [511:0] mem [0:LINES-1];
    reg [13:0]  open_row [0:7];
    reg [7:0]   open_ok;
    integer     bank_free [0:7];
    reg         busy_slot [0:RING-1];
    reg         wr_slot [0:RING-1];    // a write's line goes over the bus from here
    reg         q_v [0:MAXQ-1];
    integer     q_t [0:MAXQ-1];
    reg [IDW-1:0] q_id [0:MAXQ-1];
    reg [LW-1:0]  q_line [0:MAXQ-1];

    integer i, k, now = 0, start, ready, t, ok, nq;
    integer reads = 0, writes = 0, acts = 0, row_hits = 0, max_out = 0, outstanding = 0;
    integer wpend = 0;
    initial begin
        for (i = 0; i < LINES; i = i + 1) mem[i] = 512'd0;
        for (i = 0; i < 8; i = i + 1) bank_free[i] = 0;
        for (i = 0; i < RING; i = i + 1) begin
            busy_slot[i] = 1'b0;
            wr_slot[i] = 1'b0;
        end
        m_pend = 0;
        for (i = 0; i < MAXQ; i = i + 1) q_v[i] = 1'b0;
        open_ok = 8'd0;
        m_rvalid = 1'b0;
    end

    wire [2:0]    bank = m_addr[15:13];
    wire [13:0]   row = m_addr[29:16];
    wire [LW-1:0] line = m_addr[LW+5:6];
    wire          rhit = open_ok[bank] && open_row[bank] == row;

    always @(posedge clk) begin
        // `now` is the cycle that this edge ends; a response due in cycle
        // now + 1 is put on the outputs here
        m_rvalid <= 1'b0;
        for (k = 0; k < MAXQ; k = k + 1)
            if (q_v[k] && q_t[k] == now + 1) begin
                m_rvalid <= 1'b1;
                m_rid <= q_id[k];
                m_rdata <= mem[q_line[k]];
                q_v[k] = 1'b0;
                outstanding = outstanding - 1;
            end
        busy_slot[now % RING] = 1'b0;
        if (wr_slot[now % RING]) begin
            wr_slot[now % RING] = 1'b0;
            wpend = wpend - 1;
        end
        if (m_req) begin
            start = now > bank_free[bank] ? now : bank_free[bank];
            if (rhit) begin
                row_hits = row_hits + 1;
                ready = start + T_HIT;
                bank_free[bank] = start + T_BUS;
            end else begin
                acts = acts + 1;
                ready = start + T_MISS;
                bank_free[bank] = start + T_RC;
            end
            open_row[bank] = row;
            open_ok[bank] = 1'b1;
            if (m_near) ready = ready - T_NEAR;
            // first bus slot of T_BUS free cycles at or after `ready`
            t = m_we ? start + 1 : ready;
            ok = 0;
            while (!ok) begin
                ok = 1;
                for (i = 0; i < T_BUS; i = i + 1) if (busy_slot[(t + i) % RING]) ok = 0;
                if (!ok) t = t + 1;
            end
            if (t - now > RING - 64) begin
                $display("dram_model: horizon %0d cycles exceeds the ring", t - now);
                $finish;
            end
            for (i = 0; i < T_BUS; i = i + 1) busy_slot[(t + i) % RING] = 1'b1;
            if (m_we) begin
                writes = writes + 1;
                wr_slot[t % RING] = 1'b1;
                wpend = wpend + 1;
                for (i = 0; i < 16; i = i + 1)
                    if (m_wmask[i]) mem[line][i * 32 +: 32] = m_wdata[i * 32 +: 32];
            end else begin
                reads = reads + 1;
                nq = -1;
                for (k = MAXQ - 1; k >= 0; k = k - 1) if (!q_v[k]) nq = k;
                if (nq < 0) begin
                    $display("dram_model: more than %0d reads outstanding", MAXQ);
                    $finish;
                end
                q_v[nq] = 1'b1;
                q_t[nq] = t;
                q_id[nq] = m_id;
                q_line[nq] = line;
                outstanding = outstanding + 1;
                if (outstanding > max_out) max_out = outstanding;
            end
        end
        m_pend <= outstanding + wpend;
        now = now + 1;
    end
endmodule
