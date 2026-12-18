// SPDX-License-Identifier: Apache-2.0
// Behavioural DRAM behind one controller, one 64-byte line per request
// (docs/memori-struktur.md). Not synthesised: its energy is priced per event
// (row activation, line read, line write) from the counters it keeps.
//
// - Address map: line column addr[12:6] (8 KiB rows), bank addr[15:13]
//   (8 banks), row addr[31:16]. Open-page policy: a request to the open row
//   of its bank is a row hit, otherwise the bank is precharged and the new
//   row activated.
// - Latency in clock cycles from the request to the data, end to end
//   (controller, PHY, device): T_HIT for a row hit, T_MISS for a row miss.
//   At 1 GHz the defaults are 60 ns and 100 ns, the usual loaded figures of a
//   DDR4 system; they are parameters so that the results can be redone
//   for other values.
// - Writes are posted: acknowledged after T_WACK cycles, their row effect
//   applied at once.
// - One request at a time (m_req for one cycle while idle).
module dram_model #(
    parameter LINES = 32768,       // 2 MiB
    parameter LW = 15,             // log2(LINES)
    parameter T_HIT = 60,
    parameter T_MISS = 100,
    parameter T_WACK = 4
) (
    input  wire         clk,
    input  wire         m_req,
    input  wire         m_we,
    input  wire [31:0]  m_addr,
    input  wire [511:0] m_wdata,
    output reg          m_ack,
    output reg          m_rvalid,
    output reg  [511:0] m_rdata
);
    reg [511:0] mem [0:LINES-1];
    reg [15:0]  open_row [0:7];
    reg [7:0]   open_ok;
    integer i;
    integer reads = 0, writes = 0, acts = 0, row_hits = 0;
    initial begin
        for (i = 0; i < LINES; i = i + 1) mem[i] = 512'd0;
        open_ok = 8'd0;
        m_ack = 1'b0;
        m_rvalid = 1'b0;
    end

    wire [2:0]  bank = m_addr[15:13];
    wire [15:0] row = m_addr[31:16];
    wire [LW-1:0] line = m_addr[LW+5:6];
    wire        rhit = open_ok[bank] && open_row[bank] == row;

    integer wait_n = 0;
    reg     busy = 1'b0, busy_we;
    reg [LW-1:0] busy_line;
    always @(posedge clk) begin
        m_ack <= 1'b0;
        m_rvalid <= 1'b0;
        if (m_req && !busy) begin
            if (rhit) row_hits = row_hits + 1;
            else acts = acts + 1;
            open_row[bank] <= row;
            open_ok[bank] <= 1'b1;
            busy <= 1'b1;
            busy_we <= m_we;
            busy_line <= line;
            if (m_we) begin
                writes = writes + 1;
                mem[line] <= m_wdata;
                wait_n = T_WACK - 1;
            end else begin
                reads = reads + 1;
                wait_n = (rhit ? T_HIT : T_MISS) - 1;
            end
        end else if (busy) begin
            if (wait_n <= 1) begin
                busy <= 1'b0;
                if (busy_we) m_ack <= 1'b1;
                else begin
                    m_rvalid <= 1'b1;
                    m_rdata <= mem[busy_line];
                end
            end
            wait_n = wait_n - 1;
        end
    end
endmodule
