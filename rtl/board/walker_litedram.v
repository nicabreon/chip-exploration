// SPDX-License-Identifier: Apache-2.0
// The walker (rtl/ref/walker.v) beside the DDR3 controller of a LiteX SoC
// on the Nexys Video, with a meter of DRAM reads in flight.
//
// CPU side: a 32-bit Wishbone slave (LiteX style: word address, cyc/stb/ack).
//   Word offsets 0x00..0x3c are the walker's registers (see walker.v); a read
//   of a result waits for one, so ack can come late. 0x40 and up belong to
//   the meter:
//     0x40 R  walker reads in flight now (its own; the sum and the LEDs take
//             those of the walker beside it too)
//     0x44 R  other masters' reads in flight now (the CPU)
//     0x48 R  cycles counted, low word    0x4c R  high word
//     0x50 R  sum of reads in flight over those cycles, low   0x54 R  high
//             (average in flight = sum / cycles: Little's law in hardware)
//     0x58 W  any value: clear the cycle and sum counters
//   0x80 and up start a batch, one command for an array of GETs
//   (walk_batch.v, through its own AXI port to the CPU's coherent DMA port):
//     0x80 W  key array    0x84 W  bucket number array    0x88 W  value array
//     0x8c W  number of GETs: starts the batch
//     0x90 R  values in memory so far, in order           0x94 R  1 while busy
//   0xa0 and up hand a table over: write back what the CPU's cache still holds
//   of it (walk_clean.v, which watches the CPU's memory port):
//     0xa0 W  first address    0xa4 W  number of 64-byte lines: starts
//     0xa8 R  lines still to do                0xac R  lines it had to read
//     0xb0 W  16 MiB region to watch: set it before building the table
//   While a batch runs, the walker's registers 0x00..0x3c read 0 and ignore
//   writes.
// DRAM side: 8 read-only LiteDRAM native ports of 128 bits (16 bytes a beat),
//   each in order, one for each bank of the DRAM: LiteDRAM's crossbar lets a
//   port use one bank at a time, so with a single port reads of different
//   banks would wait for each other. The ports share the read data, as they do
//   in LiteDRAM (one bank answers in a cycle).
//   The walker asks for 64-byte lines (or, when it sums rows, for each of a
//   line's four beats); a node or bucket it needs lies in one
//   16-byte beat (nodes 32-byte aligned, fields in its first 16 bytes), so
//   the bridge reads only that beat and places it in the line at its offset.
//   DRAM starts at physical address BASE.
// LEDs: a bar of all reads in flight (walker + CPU), one LED each, 8 at most.
module walker_litedram #(
    parameter [31:0] BASE = 32'h80000000,
    parameter AW = 25,                     // native port address bits (16-byte units)
    parameter BANK_LSB = 7,                // lowest of the 3 bank bits in it
    parameter RW = 18,                     // log2(lines walk_clean watches): 16 MiB
    parameter UPGRADE = 0                  // see walk_clean.v: 0 for Rocket, 1 for NaxRiscv
) (
    input  wire          clk,
    input  wire          rst,
    // Wishbone slave
    input  wire [29:0]   wb_adr,
    input  wire [31:0]   wb_dat_w,
    output reg  [31:0]   wb_dat_r,
    input  wire [3:0]    wb_sel,
    input  wire          wb_cyc,
    input  wire          wb_stb,
    input  wire          wb_we,
    output reg           wb_ack,
    // LiteDRAM native read ports, bit or field b for bank b
    output wire [7:0]    cmd_valid,
    input  wire [7:0]    cmd_ready,
    output wire [8*AW-1:0] cmd_addr,
    input  wire [7:0]    rdata_valid,
    output wire [7:0]    rdata_ready,
    input  wire [127:0]  rdata_data,
    // reads of the other masters, for the meter (pulses)
    input  wire          cpu_rd_issue,
    input  wire          cpu_rd_done,
    output reg  [7:0]    leds,
    // reads in flight of another walker (kv_litedram.v), counted with these
    input  wire [5:0]    other_in,
    // the CPU's memory port, watched: address handshakes and write answers
    input  wire          cpu_ar,
    input  wire [31:0]   cpu_ar_addr,
    input  wire          cpu_ar_line,      // a whole 64-byte line
    input  wire          cpu_aw,
    input  wire [31:0]   cpu_aw_addr,
    input  wire          cpu_b,
    // AXI4 master, 64 bits: bursts of 8 beats for the batches (ids 0..1; all
    // writes), single beats for walk_clean (ids 2..3)
    output reg           ar_valid,
    input  wire          ar_ready,
    output reg  [31:0]   ar_addr,
    output reg  [2:0]    ar_id,
    output reg  [7:0]    ar_len,
    input  wire          r_valid,
    output wire          r_ready,
    input  wire [63:0]   r_data,
    input  wire [2:0]    r_id,
    output wire          aw_valid,
    input  wire          aw_ready,
    output wire [31:0]   aw_addr,
    output wire          w_valid,
    input  wire          w_ready,
    output wire [63:0]   w_data,
    output wire [7:0]    w_strb,
    output wire          w_last,
    input  wire          b_valid,
    output wire          b_ready
);
    // ------------------------------------------------ walker
    wire         mm_en, mm_wait;
    wire [31:0]  mm_rdata;
    wire         d_req;
    wire [31:0]  d_addr;
    wire [4:0]   d_id;
    wire [1:0]   d_sub;
    reg          d_rvalid;
    reg  [4:0]   d_rid;
    reg  [511:0] d_rdata;
    wire [7:0]   off = {wb_adr[5:0], 2'b00};
    wire         bat_busy, e_en, e_we;
    wire [7:0]   e_addr;
    wire [31:0]  e_wdata, bat_done;
    wire         to_walker = off < 8'h40 && !bat_busy;
    // the batch engine has the walker's registers while it runs
    wire         m_en = bat_busy ? e_en : mm_en;
    wire         m_we = bat_busy ? e_we : wb_we;
    wire [7:0]   m_addr = bat_busy ? e_addr : off;
    wire [31:0]  m_wdata = bat_busy ? e_wdata : wb_dat_w;

    walker #(.SUM(1)) u_walker (
        .clk(clk), .rst(rst),
        .mm_en(m_en), .mm_we(m_we), .mm_addr(m_addr), .mm_wdata(m_wdata),
        .mm_rdata(mm_rdata), .mm_wait(mm_wait),
        .d_req(d_req), .d_addr(d_addr), .d_id(d_id), .d_sub(d_sub),
        .d_rvalid(d_rvalid), .d_rid(d_rid), .d_rdata(d_rdata)
    );

    // ------------------------------------------------ Wishbone
    // one access at a time: start it, then ack a write (or a meter read) the
    // next cycle, a walker read once the walker has its result
    reg        busy, b_we, b_walk;
    reg [7:0]  b_off;
    wire       start = wb_cyc && wb_stb && !busy && !wb_ack;
    assign mm_en = start && to_walker;
    reg  [31:0] meter_r;
    always @(posedge clk) begin
        wb_ack <= 1'b0;
        if (rst) begin
            busy <= 1'b0;
        end else if (start) begin
            busy <= 1'b1;
            b_we <= wb_we;
            b_walk <= to_walker;
            b_off <= off;
        end else if (busy) begin
            if (b_we || !b_walk) begin
                busy <= 1'b0;
                wb_ack <= 1'b1;
                wb_dat_r <= b_walk ? 32'd0 : meter_r;
            end else if (!mm_wait) begin
                busy <= 1'b0;
                wb_ack <= 1'b1;
                wb_dat_r <= mm_rdata;
            end
        end
    end

    // ------------------------------------------------ batches
    wire         q_v, q_ready, c_v, c_ready;
    wire [31:0]  q_a, c_a, cl_todo, cl_reads;
    wire [2:0]   q_id, c_id;
    walk_batch u_batch (
        .clk(clk), .rst(rst),
        .cfg_we(start && wb_we && off[7:4] == 4'h8), .cfg_reg(off[3:2]), .cfg_wdata(wb_dat_w),
        .busy(bat_busy), .done_n(bat_done),
        .mm_en(e_en), .mm_we(e_we), .mm_addr(e_addr), .mm_wdata(e_wdata),
        .mm_rdata(mm_rdata), .mm_wait(mm_wait),
        .go(m_en && m_we && m_addr == 8'h14),
        .ar_valid(q_v), .ar_ready(q_ready), .ar_addr(q_a), .ar_id(q_id),
        .r_valid(r_valid), .r_ready(r_ready), .r_data(r_data), .r_id(r_id),
        .aw_valid(aw_valid), .aw_ready(aw_ready), .aw_addr(aw_addr),
        .w_valid(w_valid), .w_ready(w_ready), .w_data(w_data), .w_strb(w_strb), .w_last(w_last),
        .b_valid(b_valid), .b_ready(b_ready)
    );

    // ------------------------------------------------ handing a table over
    walk_clean #(.RW(RW), .UPGRADE(UPGRADE)) u_clean (
        .clk(clk), .rst(rst),
        .cfg_we(start && wb_we && (off[7:4] == 4'ha || off[7:4] == 4'hb)), .cfg_reg(off[4:2]), .cfg_wdata(wb_dat_w),
        .todo(cl_todo), .reads(cl_reads),
        .m_ar(cpu_ar), .m_ar_addr(cpu_ar_addr), .m_ar_line(cpu_ar_line),
        .m_aw(cpu_aw), .m_aw_addr(cpu_aw_addr), .m_b(cpu_b),
        .ar_valid(c_v), .ar_ready(c_ready), .ar_addr(c_a), .ar_id(c_id),
        .r_valid(r_valid), .r_id(r_id)
    );
    // both share the read address channel, through a register
    wire         ar_slot = !ar_valid || ar_ready;
    assign c_ready = ar_slot;
    assign q_ready = ar_slot && !c_v;
    always @(posedge clk) begin
        if (rst) ar_valid <= 1'b0;
        else if (ar_slot) ar_valid <= c_v || q_v;
        if (ar_slot) begin
            ar_addr <= c_v ? c_a : q_a;
            ar_id <= c_v ? c_id : q_id;
            ar_len <= c_v ? 8'd0 : 8'd7;
        end
    end

    // ------------------------------------------------ DRAM bridge
    // one queue for each bank, on a port of its own. At most 32 walker requests
    // are outstanding (one per context, four when it sums rows), so 32-deep
    // queues never overflow.
    localparam BB = 3;                     // 8 banks
    wire [31:0]  rel = d_addr - BASE;
    wire [AW-1:0] unit = {rel[AW+3:6], d_sub};
    wire [BB-1:0] ubank = unit[BANK_LSB +: BB];
    wire [7:0]   issue = cmd_valid & cmd_ready;
    wire [7:0]   back = rdata_valid;       // one bit at most: the data are shared
    wire [55:0]  back_tag;
    assign rdata_ready = 8'hff;
    genvar g;
    generate
        for (g = 0; g < 8; g = g + 1) begin : bank
            // {id, 16-byte slot in the line, address without the bank}
            reg [6+AW-BB:0] q [0:31];
            reg [6:0]       tq [0:31];     // tags of the reads on their way
            reg [5:0]       q_h, q_t, t_h, t_t;
            reg             v;
            reg [6+AW-BB:0] c;             // the command at the port
            wire            pop = q_h != q_t && (!v || cmd_ready[g]);
            assign cmd_valid[g] = v;
            assign cmd_addr[g*AW +: AW] = {c[AW-BB-1:BANK_LSB], g[BB-1:0], c[BANK_LSB-1:0]};
            assign back_tag[g*7 +: 7] = tq[t_h[4:0]];
            always @(posedge clk) begin
                if (d_req && ubank == g)
                    q[q_t[4:0]] <= {d_id, d_sub, unit[AW-1:BANK_LSB+BB], unit[BANK_LSB-1:0]};
                if (pop) c <= q[q_h[4:0]];
                if (issue[g]) tq[t_t[4:0]] <= c[6+AW-BB -: 7];
                if (rst) begin
                    q_h <= 0; q_t <= 0; t_h <= 0; t_t <= 0; v <= 1'b0;
                end else begin
                    if (d_req && ubank == g) q_t <= q_t + 1'b1;
                    if (pop) q_h <= q_h + 1'b1;
                    v <= pop || (v && !cmd_ready[g]);
                    if (issue[g]) t_t <= t_t + 1'b1;
                    if (back[g]) t_h <= t_h + 1'b1;
                end
            end
        end
    endgenerate
    reg [6:0]    bt;
    reg [3:0]    n_issue;
    integer      k;
    always @(*) begin
        bt = 7'd0;
        n_issue = 4'd0;
        for (k = 0; k < 8; k = k + 1) begin
            if (back[k]) bt = bt | back_tag[k*7 +: 7];
            n_issue = n_issue + issue[k];
        end
    end
    always @(posedge clk) begin
        d_rvalid <= !rst && back != 0;
        d_rid <= bt[6:2];
        d_rdata <= {384'd0, rdata_data} << (bt[1:0] * 128);
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (!rst && (back & (back - 8'd1)) != 0) begin
        $display("FAIL two banks answered in one cycle");
        $finish;
    end
`endif

    // ------------------------------------------------ meter
    reg [7:0]  w_in, c_in;
    reg [63:0] cycles, sum;
    wire [8:0] all = w_in + c_in + other_in;
    always @(posedge clk) begin
        if (rst) begin
            w_in <= 0; c_in <= 0; cycles <= 0; sum <= 0; leds <= 0;
        end else begin
            w_in <= w_in + n_issue - (back != 0);
            c_in <= c_in + cpu_rd_issue - cpu_rd_done;
            if (start && wb_we && off == 8'h58) begin
                cycles <= 0;
                sum <= 0;
            end else begin
                cycles <= cycles + 1'b1;
                sum <= sum + all;
            end
            leds <= all >= 8 ? 8'hff : (8'hff >> (8 - all));
        end
    end
    always @(*) begin
        case (b_off)
        8'h40: meter_r = w_in;
        8'h44: meter_r = c_in;
        8'h48: meter_r = cycles[31:0];
        8'h4c: meter_r = cycles[63:32];
        8'h50: meter_r = sum[31:0];
        8'h54: meter_r = sum[63:32];
        8'h90: meter_r = bat_done;
        8'h94: meter_r = {31'd0, bat_busy};
        8'ha8: meter_r = cl_todo;
        8'hac: meter_r = cl_reads;
        default: meter_r = 32'd0;
        endcase
    end
endmodule
