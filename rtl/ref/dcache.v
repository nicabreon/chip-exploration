// SPDX-License-Identifier: Apache-2.0
// Data cache for the reference RV32I core (rtl/ref/rv32_core.v): the
// baseline "CPU + cache + DRAM" system against which a memory that knows its
// data structures is measured (docs/memori-struktur.md).
//
// - Addresses with bit 31 clear go to the on-chip SRAM port (s_*) uncached,
//   as before: code, stack and small data. Addresses with bit 31 set are
//   DRAM, cached here.
// - 16 KiB, direct-mapped (one tag compare, no way select), 64-byte lines,
//   write-back, write-allocate, blocking: one miss at a time. c_hold stops
//   the core's clock (a clock gate outside both) from the cycle the miss is
//   found until the cycle its data is on c_rdata; the core keeps presenting
//   its next request meanwhile, and it is taken only once c_hold drops.
// - Timing as the core expects of its data port: request in EX (cycle t),
//   tag and line read at the end of t, hit or miss known in t + 1, load data
//   on c_rdata in t + 1 for a hit, in the cycle c_hold drops for a miss. A
//   store that hits writes its bytes at the end of t + 1.
// - Tag and data arrays are rtl/ref/sram_line.v (not synthesised; priced per
//   access). The DRAM side (m_*) is one line per request: m_req for one
//   cycle, then m_ack for a write or m_rvalid with m_rdata for a read.
module dcache #(
    parameter LINES = 256,
    parameter IW = 8              // log2(LINES)
) (
    input  wire         clk,
    input  wire         rst,
    // core
    input  wire         c_en,
    input  wire [31:0]  c_addr,
    input  wire [3:0]   c_we,
    input  wire [31:0]  c_wdata,
    output reg  [31:0]  c_rdata,
    output wire         c_hold,
    // on-chip SRAM, uncached
    output wire         s_en,
    output wire [31:0]  s_addr,
    output wire [3:0]   s_we,
    output wire [31:0]  s_wdata,
    input  wire [31:0]  s_rdata,
    // DRAM, one line per request
    output reg          m_req,
    output reg          m_we,
    output reg  [31:0]  m_addr,
    output reg  [511:0] m_wdata,
    input  wire         m_ack,
    input  wire         m_rvalid,
    input  wire [511:0] m_rdata
);
    localparam TW = 32 - IW - 6;  // tag bits
    localparam S_IDLE = 2'd0, S_WBW = 2'd1, S_RDW = 2'd2, S_DONE = 2'd3;

    reg [1:0] state;
    wire miss;
    // a new request is taken except while a miss is outstanding; the core
    // sends none then (its port is gated by c_hold)
    wire accept = (state == S_IDLE && !miss) || state == S_DONE;

    assign s_en = c_en & ~c_addr[31] & accept;
    assign s_addr = c_addr;
    assign s_we = c_we;
    assign s_wdata = c_wdata;

    // the request of the previous cycle
    reg         q_valid, q_cached;
    reg  [31:0] q_addr, q_wdata;
    reg  [3:0]  q_we;
    wire [IW-1:0] q_idx = q_addr[IW+5:6];
    wire [3:0]    q_word = q_addr[5:2];
    always @(posedge clk) begin
        if (rst) begin
            q_valid <= 1'b0;
        end else if (accept) begin
            q_valid <= c_en;
            q_cached <= c_addr[31];
            q_addr <= c_addr;
            q_we <= c_we;
            q_wdata <= c_wdata;
        end
    end

    // arrays
    wire          rd_en = c_en & c_addr[31] & accept;
    wire [IW-1:0] c_idx = c_addr[IW+5:6];
    wire [23:0]   tag_rd;
    wire [511:0]  line_rd;
    reg  [2:0]    tag_wbe;
    reg  [23:0]   tag_wd;
    reg  [63:0]   line_wbe;
    reg  [511:0]  line_wd;
    sram_line #(.WORDS(LINES), .AW(IW), .W(24)) tags (
        .clk(clk), .re(rd_en), .ra(c_idx), .rd(tag_rd),
        .wbe(tag_wbe), .wa(q_idx), .wd(tag_wd));
    sram_line #(.WORDS(LINES), .AW(IW), .W(512)) data (
        .clk(clk), .re(rd_en), .ra(c_idx), .rd(line_rd),
        .wbe(line_wbe), .wa(q_idx), .wd(line_wd));

    wire          t_valid = tag_rd[TW+1];
    wire          t_dirty = tag_rd[TW];
    wire [TW-1:0] t_tag = tag_rd[TW-1:0];
    wire          lookup = state == S_IDLE && q_valid && q_cached;
    wire          hit = t_valid && t_tag == q_addr[31:IW+6];
    assign        miss = lookup && !hit;
    wire          is_st = q_we != 4'b0;

    assign c_hold = miss || (state != S_IDLE && state != S_DONE);

    // bytes of the store in the line
    wire [63:0]  st_wbe = {60'd0, q_we} << {q_word, 2'b00};
    reg  [511:0] st_mask;
    integer k;
    always @(*) for (k = 0; k < 64; k = k + 1) st_mask[k * 8 +: 8] = {8{st_wbe[k]}};

    reg [31:0]  fill_word;
    always @(*) begin
        tag_wbe = 3'b000;
        tag_wd = 24'd0;
        tag_wd[TW+1] = 1'b1;
        tag_wd[TW] = 1'b1;
        tag_wd[TW-1:0] = q_addr[31:IW+6];
        line_wbe = 64'd0;
        line_wd = {16{q_wdata}};
        if (lookup && hit && is_st) begin
            tag_wbe = 3'b111;                  // mark dirty
            line_wbe = st_wbe;
        end
        if (state == S_RDW && m_rvalid) begin
            tag_wbe = 3'b111;
            tag_wd[TW] = is_st;
            line_wbe = {64{1'b1}};
            line_wd = (m_rdata & ~st_mask) | ({16{q_wdata}} & st_mask);
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            state <= S_IDLE;
            m_req <= 1'b0;
        end else begin
            m_req <= 1'b0;
            case (state)
            S_IDLE, S_DONE: begin
                state <= S_IDLE;
                if (miss) begin
                    if (t_valid && t_dirty) begin
                        state <= S_WBW;
                        m_req <= 1'b1;
                        m_we <= 1'b1;
                        m_addr <= {t_tag, q_idx, 6'd0};
                        m_wdata <= line_rd;
                    end else begin
                        state <= S_RDW;
                        m_req <= 1'b1;
                        m_we <= 1'b0;
                        m_addr <= {q_addr[31:6], 6'd0};
                    end
                end
            end
            S_WBW: if (m_ack) begin
                state <= S_RDW;
                m_req <= 1'b1;
                m_we <= 1'b0;
                m_addr <= {q_addr[31:6], 6'd0};
            end
            S_RDW: if (m_rvalid) begin
                state <= S_DONE;
                fill_word <= m_rdata[q_word * 32 +: 32];
            end
            default: state <= S_IDLE;
            endcase
        end
    end

    always @(*) begin
        if (state == S_DONE)
            c_rdata = fill_word;
        else if (q_cached)
            c_rdata = line_rd[q_word * 32 +: 32];
        else
            c_rdata = s_rdata;
    end
endmodule
