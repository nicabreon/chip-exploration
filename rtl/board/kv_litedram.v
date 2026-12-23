// SPDX-License-Identifier: Apache-2.0
// The walker that owns its hash table (system S2, rtl/ref/kv_walker.v) beside
// the DDR3 controller of a LiteX SoC on the Nexys Video. It stands beside S1
// (walker_litedram.v), with registers and DRAM ports of its own.
//
// CPU side: a 32-bit Wishbone slave (LiteX style: word address, cyc/stb/ack).
//   Offsets 0x00..0x4c are the registers of kv_walker.v; a read of a result
//   waits for one, so ack can come late. The rest reads 0.
// The table: 8 LiteDRAM native ports of 128 bits (16 bytes a beat), one for
//   each bank of the DRAM, for reads and writes. A port serves its requests in
//   order and an address always goes to the same port, so a read finds what
//   was written before it. A bucket or a node's fields lie in one beat (nodes
//   32-byte aligned, fields in their first 16 bytes), so each request is one
//   beat. LiteDRAM takes a write's data at a time of its own choosing without
//   asking whether they are there: they are queued together with the command.
//   When a bank's queue is full the walker waits (d_ready).
//   These ports go past the CPU's caches: no program may touch the table, and
//   no cache may hold a changed line of it when the walker starts.
// The batch lists (d_nc): an AXI4 master of 64 bits on the CPU's coherent DMA
//   port, in bursts of 8 beats, so the CPU uses them as ordinary memory. A line
//   of results counts as written when its write answer comes.
// DRAM starts at physical address BASE.
module kv_litedram #(
    parameter [31:0] BASE = 32'h80000000,
    parameter AW = 25,                     // native port address bits (16-byte units)
    parameter BANK_LSB = 7,                // lowest of the 3 bank bits in it
    parameter C = 8,                       // operations walked at once (32 at most)
    parameter CW = 3,                      // log2(C)
    parameter FS = 1024,                   // freed nodes kept for reuse
    parameter FSW = 10,                    // log2(FS)
    parameter QA = 4,                      // log2(requests waiting for each bank)
    parameter NLW = 2                      // log2(lines of the operation list in flight)
) (
    input  wire          clk,
    input  wire          rst,
    // Wishbone slave
    input  wire [29:0]   wb_adr,
    input  wire [31:0]   wb_dat_w,
    output reg  [31:0]   wb_dat_r,
    input  wire          wb_cyc,
    input  wire          wb_stb,
    input  wire          wb_we,
    output reg           wb_ack,
    // LiteDRAM native ports, bit or field b for bank b
    output wire [7:0]    cmd_valid,
    input  wire [7:0]    cmd_ready,
    output wire [7:0]    cmd_we,
    output wire [8*AW-1:0] cmd_addr,
    output wire [7:0]    wdata_valid,
    input  wire [7:0]    wdata_ready,
    output wire [8*128-1:0] wdata_data,
    output wire [8*16-1:0]  wdata_we,
    input  wire [7:0]    rdata_valid,
    output wire [7:0]    rdata_ready,
    input  wire [127:0]  rdata_data,       // the same for all ports
    output reg  [5:0]    in_flight,        // DRAM reads under way, for the meter
    // AXI4 master, 64 bits, bursts of 8 beats
    output reg           ar_valid,
    input  wire          ar_ready,
    output reg  [31:0]   ar_addr,
    output reg  [NLW-1:0] ar_id,
    input  wire          r_valid,
    output wire          r_ready,
    input  wire [63:0]   r_data,
    input  wire [NLW-1:0] r_id,
    output reg           aw_valid,
    input  wire          aw_ready,
    output reg  [31:0]   aw_addr,
    output wire          w_valid,
    input  wire          w_ready,
    output wire [63:0]   w_data,
    output wire [7:0]    w_strb,
    output wire          w_last,
    input  wire          b_valid,
    output wire          b_ready
);
    localparam NL = 1 << NLW;
    localparam IW = C + NL > 32 ? 6 : 5;   // bits of a slot: C operations and NL lines of the list
    // ------------------------------------------------ walker
    wire         mm_en, mm_wait;
    wire [31:0]  mm_rdata;
    wire         d_req, d_we, d_nc, d_ready;
    wire [31:0]  d_addr;
    wire [511:0] d_wdata;
    wire [15:0]  d_wmask;
    wire [IW:0]  d_id;
    wire [1:0]   d_beat;
    reg          d_rvalid;
    reg  [IW:0]  d_rid;
    reg  [511:0] d_rdata;
    wire [7:0]   off = {wb_adr[5:0], 2'b00};
    wire         mine = off < 8'h50;
    kv_walker #(.C(C), .CW(CW), .IW(IW), .NL(NL), .FS(FS), .FSW(FSW), .OQ(C > 16 ? 128 : 64), .OQW(C > 16 ? 7 : 6)) u_kv (
        .clk(clk), .rst(rst),
        .mm_en(mm_en), .mm_we(wb_we), .mm_addr(off), .mm_wdata(wb_dat_w),
        .mm_rdata(mm_rdata), .mm_wait(mm_wait),
        .d_req(d_req), .d_ready(d_ready), .d_we(d_we), .d_nc(d_nc), .d_addr(d_addr),
        .d_wdata(d_wdata), .d_wmask(d_wmask), .d_id(d_id), .d_beat(d_beat),
        .d_posted(b_valid),
        .d_rvalid(d_rvalid), .d_rid(d_rid), .d_rdata(d_rdata)
    );

    // ------------------------------------------------ Wishbone
    // one access at a time: start it, then ack a write the next cycle, a read
    // once the walker has its result
    reg          busy, b_we, b_mine;
    wire         start = wb_cyc && wb_stb && !busy && !wb_ack;
    assign mm_en = start && mine;
    always @(posedge clk) begin
        wb_ack <= 1'b0;
        if (rst) busy <= 1'b0;
        else if (start) begin
            busy <= 1'b1;
            b_we <= wb_we;
            b_mine <= mine;
        end else if (busy && (b_we || !b_mine || !mm_wait)) begin
            busy <= 1'b0;
            wb_ack <= 1'b1;
            wb_dat_r <= b_mine ? mm_rdata : 32'd0;
        end
    end

    // ------------------------------------------------ the table: a queue for each bank
    localparam BB = 3, D = 1 << QA;
    wire [31:0]  rel = d_addr - BASE;
    wire [AW-1:0] unit = {rel[AW+3:6], d_beat};
    wire [BB-1:0] ubank = unit[BANK_LSB +: BB];
    wire [7:0]   room;
    wire         t_push = d_req && !d_nc && room[ubank];
    wire [7:0]   issue = cmd_valid & cmd_ready & ~cmd_we;       // reads
    wire [7:0]   back = rdata_valid;                            // one bit at most
    localparam   TW = IW + 2;                                   // {slot, beat}
    wire [8*TW-1:0] back_tag;
    assign rdata_ready = 8'hff;
    genvar g;
    generate
        for (g = 0; g < 8; g = g + 1) begin : bank
            // {write, slot, beat of the line, address without the bank}
            reg [TW+AW-BB:0] q [0:D-1];
            reg [143:0]     wq [0:D-1];    // {mask, data} of the writes
            reg [TW-1:0]    tq [0:31];     // {slot, beat} of the reads on their way
            reg [QA:0]      q_h, q_t, w_h, w_t;
            reg [5:0]       t_h, t_t;
            reg             v;
            reg [TW+AW-BB:0] c;            // the command at the port
            wire [QA:0]     q_n = q_t - q_h, w_n = w_t - w_h;
            wire            push = t_push && ubank == g;
            wire            pop = q_h != q_t && (!v || cmd_ready[g]);
            assign room[g] = !q_n[QA] && !w_n[QA];
            assign cmd_valid[g] = v;
            assign cmd_we[g] = c[TW+AW-BB];
            assign cmd_addr[g*AW +: AW] = {c[AW-BB-1:BANK_LSB], g[BB-1:0], c[BANK_LSB-1:0]};
            assign wdata_valid[g] = w_h != w_t;
            assign {wdata_we[g*16 +: 16], wdata_data[g*128 +: 128]} = wq[w_h[QA-1:0]];
            assign back_tag[g*TW +: TW] = tq[t_h[4:0]];
            always @(posedge clk) begin
                if (push) q[q_t[QA-1:0]] <= {d_we, d_id[IW-1:0], d_beat, unit[AW-1:BANK_LSB+BB], unit[BANK_LSB-1:0]};
                if (push && d_we) wq[w_t[QA-1:0]] <= {b_mask, d_wdata[d_beat * 128 +: 128]};
                if (pop) c <= q[q_h[QA-1:0]];
                if (issue[g]) tq[t_t[4:0]] <= c[TW-1+AW-BB -: TW];
                if (rst) begin
                    q_h <= 0; q_t <= 0; w_h <= 0; w_t <= 0; t_h <= 0; t_t <= 0; v <= 1'b0;
                end else begin
                    if (push) q_t <= q_t + 1'b1;
                    if (push && d_we) w_t <= w_t + 1'b1;
                    if (wdata_ready[g]) w_h <= w_h + 1'b1;
                    if (pop) q_h <= q_h + 1'b1;
                    v <= pop || (v && !cmd_ready[g]);
                    if (issue[g]) t_t <= t_t + 1'b1;
                    if (back[g]) t_h <= t_h + 1'b1;
                end
            end
        end
    endgenerate
    wire [3:0]   w_mask = d_wmask[d_beat * 4 +: 4];
    wire [15:0]  b_mask = {{4{w_mask[3]}}, {4{w_mask[2]}}, {4{w_mask[1]}}, {4{w_mask[0]}}};
    reg [TW-1:0] bt;
    reg [3:0]    n_issue;
    integer      k;
    always @(*) begin
        bt = {TW{1'b0}};
        n_issue = 4'd0;
        for (k = 0; k < 8; k = k + 1) begin
            if (back[k]) bt = bt | back_tag[k*TW +: TW];
            n_issue = n_issue + issue[k];
        end
    end
    always @(posedge clk)
        if (rst) in_flight <= 6'd0;
        else in_flight <= in_flight + n_issue - (back != 0);

    // ------------------------------------------------ the operation list: lines read
    wire [IW-1:0] l_slot = d_id[IW-1:0] - C;       // 0 .. NL - 1
    wire         ar_room = !ar_valid || ar_ready;
    always @(posedge clk) begin
        if (rst) ar_valid <= 1'b0;
        else if (ar_room) ar_valid <= d_req && d_nc && !d_we;
        if (ar_room) begin
            ar_addr <= d_addr;
            ar_id <= l_slot[NLW-1:0];
        end
    end
    // beats come in any order between lines, in order within one
    assign r_ready = 1'b1;
    reg [2:0]    l_n [0:NL-1];
    reg [NL-1:0] l_full;
    reg [NLW-1:0] l_go;                    // a full line
    wire         l_send = l_full != 0 && back == 0;             // the banks' answers go first
    integer      z;
    always @(*) begin
        l_go = {NLW{1'b0}};
        for (z = NL - 1; z >= 0; z = z - 1) if (l_full[z]) l_go = z;
    end
    wire [511:0] l_line;
    generate
        for (g = 0; g < 8; g = g + 1) begin : col
            reg [63:0] m [0:NL-1];
            assign l_line[g*64 +: 64] = m[l_go];
            always @(posedge clk) if (r_valid && l_n[r_id] == g) m[r_id] <= r_data;
        end
    endgenerate
    always @(posedge clk) begin
        if (rst) begin
            l_full <= {NL{1'b0}};
            for (k = 0; k < NL; k = k + 1) l_n[k] <= 3'd0;
        end else begin
            if (l_send) l_full[l_go] <= 1'b0;
            if (r_valid) begin
                l_n[r_id] <= l_n[r_id] + 3'd1;
                if (l_n[r_id] == 3'd7) l_full[r_id] <= 1'b1;
            end
        end
        d_rvalid <= !rst && (back != 0 || l_send);
        d_rid <= back != 0 ? {1'b1, bt[TW-1:2]} : (1 << IW) + C + l_go;
        d_rdata <= back != 0 ? {384'd0, rdata_data} << (bt[1:0] * 128) : l_line;
    end

    // ------------------------------------------------ the results: one line at a time
    reg          w_on;
    reg [2:0]    w_n;
    reg [511:0]  w_line;
    reg [15:0]   w_m;
    wire         w_room = !aw_valid && !w_on;
    wire         w_take = d_req && d_nc && d_we && w_room;
    assign w_valid = w_on;
    assign w_data = w_line[63:0];
    assign w_strb = {{4{w_m[1]}}, {4{w_m[0]}}};
    assign w_last = w_n == 3'd7;
    assign b_ready = 1'b1;
    always @(posedge clk) begin
        if (rst) begin
            aw_valid <= 1'b0;
            w_on <= 1'b0;
        end else begin
            if (w_take) aw_valid <= 1'b1;
            else if (aw_ready) aw_valid <= 1'b0;
            if (w_take) w_on <= 1'b1;
            else if (w_ready && w_last) w_on <= 1'b0;
        end
        if (w_take) begin
            aw_addr <= d_addr;
            w_line <= d_wdata;
            w_m <= d_wmask;
            w_n <= 3'd0;
        end else if (w_on && w_ready) begin
            w_line <= w_line >> 64;
            w_m <= w_m >> 2;
            w_n <= w_n + 3'd1;
        end
    end

    assign d_ready = !d_nc ? room[ubank] : d_we ? w_room : ar_room;
`ifndef SYNTHESIS
    always @(posedge clk) if (!rst && (back & (back - 8'd1)) != 0) begin
        $display("FAIL two banks answered in one cycle");
        $finish;
    end
`endif
endmodule
