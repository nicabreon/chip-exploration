// SPDX-License-Identifier: Apache-2.0
// Data cache for the reference RV32I core (rtl/ref/rv32_core.v): the
// conventional "CPU + cache + DRAM" systems against which a memory that knows
// its data structures is measured (docs/structured-memory.md). S0 runs programs
// without prefetch hints on it; S0+ the same programs with them.
//
// - Addresses with bit 31 clear go to the on-chip SRAM port (s_*) uncached:
//   code, stack, small data and device registers. A device that has no
//   data for a read yet raises s_wait from the cycle after the read until
//   the cycle its data is on s_rdata; the core's clock stops meanwhile.
//   Addresses with bit 31 set are DRAM, cached.
// - 16 KiB, direct-mapped (one tag compare, no way select), 64-byte lines,
//   write-back, write-allocate.
// - Demand misses block: c_hold stops the core's clock (a clock gate outside
//   both) from the cycle the miss is found until the cycle its data is on
//   c_rdata. The core keeps presenting its next request meanwhile; it is
//   taken only in a cycle with c_hold low.
// - Prefetch hint: a load from a DRAM address with bit 30 also set
//   (0xC0000000 | a) asks for the line of a without waiting, like the
//   Zicbop prefetch.r instruction. It hits, joins a line already on its way,
//   or takes a free miss register (MSHR) and sends a read; with none free it
//   is dropped. Its load returns nothing useful.
// - Up to MSHRS lines on their way. A demand miss on a line already on its
//   way waits for it instead of asking again.
// - A line arriving from DRAM takes two cycles: F1 reads the line it
//   replaces (the core's clock is stopped for this cycle, so the single read
//   port is free), F2 writes the new line and sends the old one to DRAM if it
//   was dirty. A store that missed is merged into its line in F2.
// - Timing seen by the core, as for its plain SRAM port: request in EX
//   (cycle t), tags and line read at the end of t, hit or miss known in
//   t + 1, load data on c_rdata in the first cycle from t + 1 with c_hold low.
// - Clean: an uncached store to 0x00030000 writes every dirty line back to
//   DRAM and marks it clean, the core's clock stopped meanwhile (two cycles
//   a line, after any line still on its way has arrived). A unit that reads
//   DRAM beside the cache (the walker of system S1) needs it: data written
//   through the cache may otherwise not be in DRAM yet.
// - Tag and data arrays are rtl/ref/sram_line.v (not synthesised; priced per
//   access). DRAM side: one request per cycle at most (m_req); reads carry
//   an id (the MSHR) that comes back with the data (m_rvalid, m_rid).
module dcache #(
    parameter LINES = 256,
    parameter IW = 8,              // log2(LINES)
    parameter MSHRS = 8,
    parameter MW = 3               // log2(MSHRS), at most 4
) (
    input  wire          clk,
    input  wire          rst,
    // core
    input  wire          c_en,
    input  wire [31:0]   c_addr,
    input  wire [3:0]    c_we,
    input  wire [31:0]   c_wdata,
    output reg  [31:0]   c_rdata,
    output wire          c_hold,
    // on-chip SRAM, uncached
    output wire          s_en,
    output wire [31:0]   s_addr,
    output wire [3:0]    s_we,
    output wire [31:0]   s_wdata,
    input  wire [31:0]   s_rdata,
    input  wire          s_wait,   // the uncached device has no data yet
    // DRAM, one line per request
    output reg           m_req,
    output reg           m_we,
    output reg  [31:0]   m_addr,
    output reg  [511:0]  m_wdata,
    output reg  [3:0]    m_id,
    input  wire          m_rvalid,
    input  wire [3:0]    m_rid,
    input  wire [511:0]  m_rdata
);
    localparam TW = 31 - IW - 6;  // tag bits: addr[31] and addr[29:IW+6]
    localparam D_RUN = 2'd0, D_ALLOC = 2'd1, D_WAIT = 2'd2;

    reg  [1:0]    dstate;
    reg  [MW-1:0] wait_id;
    wire hold;
    wire accept = ~hold;
    assign c_hold = hold;

    assign s_en = c_en & ~c_addr[31] & accept;
    assign s_addr = c_addr;
    assign s_we = c_we;
    assign s_wdata = c_wdata;

    // ------------------------------------------------ the request of the last accepted cycle
    reg         q_valid, q_cached, q_pf;
    reg  [31:0] q_addr, q_wdata;
    reg  [3:0]  q_we;
    always @(posedge clk) begin
        if (rst) begin
            q_valid <= 1'b0;
        end else if (accept) begin
            q_valid <= c_en;
            q_cached <= c_addr[31];
            q_pf <= c_addr[31] & c_addr[30] & (c_we == 4'b0);
            q_addr <= {c_addr[31], 1'b0, c_addr[29:0]};
            q_we <= c_we;
            q_wdata <= c_wdata;
        end else begin
            q_valid <= 1'b0;   // looked up already; the rest is kept for a waiting miss
        end
    end
    wire [IW-1:0] q_idx = q_addr[IW+5:6];
    wire [3:0]    q_word = q_addr[5:2];
    wire [25:0]   q_line = q_addr[31:6];
    wire          is_st = q_we != 4'b0;

    // ------------------------------------------------ MSHRs
    reg  [MSHRS-1:0] mv;
    reg  [25:0]      ml [0:MSHRS-1];
    reg              m_hit_any, m_free_any;
    reg  [MW-1:0]    m_hit_id, m_free_id;
    integer k;
    always @(*) begin
        m_hit_any = 1'b0;
        m_hit_id = {MW{1'b0}};
        m_free_any = 1'b0;
        m_free_id = {MW{1'b0}};
        for (k = MSHRS - 1; k >= 0; k = k - 1) begin
            if (mv[k] && ml[k] == q_line) begin
                m_hit_any = 1'b1;
                m_hit_id = k;
            end
            if (!mv[k]) begin
                m_free_any = 1'b1;
                m_free_id = k;
            end
        end
    end

    // ------------------------------------------------ fill: F1 in the cycle the data arrives, F2 after
    wire          f1 = m_rvalid;
    reg           f2;
    reg  [MW-1:0] f_id;
    reg  [511:0]  f_data;
    wire [25:0]   f1_line = ml[m_rid[MW-1:0]];
    wire [25:0]   f_line = ml[f_id];
    wire [IW-1:0] f_idx = f_line[IW-1:0];
    always @(posedge clk) begin
        if (rst) f2 <= 1'b0;
        else f2 <= f1;
        if (f1) begin
            f_id <= m_rid[MW-1:0];
            f_data <= m_rdata;
        end
    end
    // the waiting demand miss completes in this F2
    wire f_demand = f2 && dstate == D_WAIT && f_id == wait_id;

    // ------------------------------------------------ clean: read a line, then write it back if dirty
    reg           cl_on, cl_ph;
    reg  [IW-1:0] cl_idx;
    wire          cl_go = c_en & accept & ~c_addr[31] & (c_addr == 32'h00030000) & (c_we != 4'b0);
    wire          cl_rd = cl_on & ~cl_ph & ~(|mv) & ~f1 & ~f2;
    wire          cl_wr = cl_on & cl_ph;

    // ------------------------------------------------ arrays: one read port, one write port
    wire          lookup = q_valid & q_cached;
    wire          c_rd = c_en & c_addr[31] & accept;
    wire [IW-1:0] rd_idx = f1 ? f1_line[IW-1:0] : cl_rd ? cl_idx : c_addr[IW+5:6];
    wire [23:0]   tag_rd;
    wire [511:0]  line_rd;
    reg  [2:0]    tag_wbe;
    reg  [23:0]   tag_wd;
    reg  [IW-1:0] wr_idx;
    reg  [63:0]   line_wbe;
    reg  [511:0]  line_wd;
    sram_line #(.WORDS(LINES), .AW(IW), .W(24)) tags (
        .clk(clk), .re(c_rd | f1 | cl_rd), .ra(rd_idx), .rd(tag_rd),
        .wbe(tag_wbe), .wa(wr_idx), .wd(tag_wd));
    sram_line #(.WORDS(LINES), .AW(IW), .W(512)) data (
        .clk(clk), .re(c_rd | f1 | cl_rd), .ra(rd_idx), .rd(line_rd),
        .wbe(line_wbe), .wa(wr_idx), .wd(line_wd));

    wire          t_valid = tag_rd[TW+1];
    wire          t_dirty = tag_rd[TW];
    wire [TW-1:0] t_tag = tag_rd[TW-1:0];
    wire [TW-1:0] q_tag = {q_addr[31], q_addr[29:IW+6]};
    wire          hit = t_valid && t_tag == q_tag;
    wire          d_lookup = lookup & ~q_pf;
    wire          d_miss = d_lookup & ~hit;
    wire          pf_lookup = lookup & q_pf;
    wire          pf_send = pf_lookup & ~hit & ~m_hit_any & m_free_any;

    assign hold = f1 || d_miss || dstate == D_ALLOC || (dstate == D_WAIT && !f_demand) || s_wait || cl_on;
    wire   cl_wb = cl_wr && t_valid && t_dirty;

    // store bytes in a line
    wire [63:0]  st_wbe = {60'd0, q_we} << {q_word, 2'b00};
    reg  [511:0] st_mask;
    always @(*) for (k = 0; k < 64; k = k + 1) st_mask[k * 8 +: 8] = {8{st_wbe[k]}};

    // the line F2 replaces was read in F1, so it is on line_rd / tag_rd in F2
    wire f2_wb = f2 && t_valid && t_dirty;

    always @(*) begin
        tag_wbe = 3'b000;
        tag_wd = 24'd0;
        wr_idx = q_idx;
        line_wbe = 64'd0;
        line_wd = {16{q_wdata}};
        if (f2) begin
            wr_idx = f_idx;
            tag_wbe = 3'b111;
            tag_wd[TW+1] = 1'b1;
            tag_wd[TW] = f_demand & is_st;
            tag_wd[TW-1:0] = {f_line[25], f_line[23:IW]};
            line_wbe = {64{1'b1}};
            line_wd = (f_demand && is_st) ? ((f_data & ~st_mask) | ({16{q_wdata}} & st_mask)) : f_data;
        end else if (cl_wb) begin
            wr_idx = cl_idx;                   // mark clean
            tag_wbe = 3'b111;
            tag_wd[TW+1] = 1'b1;
            tag_wd[TW] = 1'b0;
            tag_wd[TW-1:0] = t_tag;
        end else if (d_lookup && hit && is_st) begin
            tag_wbe = 3'b111;                  // mark dirty
            tag_wd[TW+1] = 1'b1;
            tag_wd[TW] = 1'b1;
            tag_wd[TW-1:0] = q_tag;
            line_wbe = st_wbe;
        end
    end

    // ------------------------------------------------ demand misses, MSHRs and DRAM requests
    // One request decision per cycle: an F2 write-back, a miss of a lookup
    // (never in F2: the core's clock was stopped in F1, so nothing was taken
    // for F2 to look up), or a waiting allocation (deferred in F2).
    wire alloc_now = (d_miss && !m_hit_any && m_free_any) ||
                     (dstate == D_ALLOC && !f2 && m_free_any);
    always @(posedge clk) begin
        if (rst) begin
            dstate <= D_RUN;
            mv <= {MSHRS{1'b0}};
            m_req <= 1'b0;
            cl_on <= 1'b0;
        end else begin
            m_req <= 1'b0;
            if (cl_go) begin
                cl_on <= 1'b1;
                cl_ph <= 1'b0;
                cl_idx <= {IW{1'b0}};
            end else if (cl_rd)
                cl_ph <= 1'b1;
            else if (cl_wr) begin
                cl_ph <= 1'b0;
                cl_idx <= cl_idx + 1'b1;
                if (&cl_idx) cl_on <= 1'b0;
            end
            if (f2) mv[f_id] <= 1'b0;
            if (f2_wb) begin
                m_req <= 1'b1;
                m_we <= 1'b1;
                m_addr <= {t_tag[TW-1], 1'b0, t_tag[TW-2:0], f_idx, 6'd0};
                m_wdata <= line_rd;
            end else if (cl_wb) begin
                m_req <= 1'b1;
                m_we <= 1'b1;
                m_addr <= {t_tag[TW-1], 1'b0, t_tag[TW-2:0], cl_idx, 6'd0};
                m_wdata <= line_rd;
            end else if (alloc_now || pf_send) begin
                m_req <= 1'b1;
                m_we <= 1'b0;
                m_addr <= {q_line, 6'd0};
                m_id <= m_free_id;
                mv[m_free_id] <= 1'b1;
                ml[m_free_id] <= q_line;
            end
            case (dstate)
            D_RUN:
                if (d_miss) begin
                    if (m_hit_any) begin
                        dstate <= D_WAIT;
                        wait_id <= m_hit_id;
                    end else if (m_free_any) begin
                        dstate <= D_WAIT;
                        wait_id <= m_free_id;
                    end else
                        dstate <= D_ALLOC;
                end
            D_ALLOC:
                if (alloc_now) begin
                    dstate <= D_WAIT;
                    wait_id <= m_free_id;
                end
            D_WAIT:
                if (f_demand) dstate <= D_RUN;
            default: dstate <= D_RUN;
            endcase
        end
    end

    // ------------------------------------------------ load data to the core
    reg        out_v;
    reg [31:0] out_w;
    always @(posedge clk) begin
        if (rst || !hold) out_v <= 1'b0;
        else if (d_lookup && hit && !is_st) begin
            out_v <= 1'b1;                     // a hit in F1: kept until taken
            out_w <= line_rd[q_word * 32 +: 32];
        end
    end
    always @(*) begin
        if (f_demand)
            c_rdata = f_data[q_word * 32 +: 32];
        else if (out_v)
            c_rdata = out_w;
        else if (lookup)
            c_rdata = line_rd[q_word * 32 +: 32];
        else
            c_rdata = s_rdata;
    end

    // a read must not arrive during F2 of another (the DRAM bus spaces them
    // T_BUS >= 4 cycles apart)
`ifndef SYNTHESIS
    always @(posedge clk) if (!rst && f1 && f2) begin
        $display("dcache: fill overlap");
        $finish;
    end
`endif
endmodule
