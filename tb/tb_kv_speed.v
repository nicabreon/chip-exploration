// SPDX-License-Identifier: Apache-2.0
// How fast is the board's S2 (rtl/board/kv_litedram.v) with C operations at once?
// Here its eight ports go to LiteDRAM's own controller and a model of the
// board's DDR3 (tools/kv-sim-dram.py), and it gets one batch of N operations
// of a mix of bench/kvstore.c on the table that program has then
// (bench/kvspeed.c). Every result is checked.
// The lists go through a ninth port, as 4 beats a line, in place of the CPU's
// coherent DMA port: a line is given LLAT cycles after its last beat, and lines
// start at least LGAP cycles apart (the CPU's port passes a line about every 14
// to 20 cycles). LGAP = 8 is as fast as its 64 bits allow.
// WQ lines of results may be on their way to memory (1: the next is taken only
// when the last is there).
// Prints cycles for an operation, without the first and the last eighth, and
// what else is of interest.
// Run by tools/sweep-kv-board.py.
`timescale 1ns/1ps
module tb_kv_speed;
    parameter C = 8, CW = 3, N = 8192, LLAT = 30, LGAP = 16, NLW = 2, WQ = 4;
    localparam AW = 20, LISTU = 20'hc0000, RESU = 20'he0000;     // units of 16 bytes: 12 and 14 MiB
    reg clk = 0, rst = 1;
    always #10 clk = ~clk;

    reg  [29:0]  wb_adr = 0;
    reg  [31:0]  wb_dat_w = 0;
    wire [31:0]  wb_dat_r;
    reg          wb_cyc = 0, wb_we = 0;
    wire         wb_ack;
    wire [8:0]   cmd_valid, cmd_ready, cmd_we, wdata_valid, wdata_ready, rdata_valid;
    wire [9*AW-1:0] cmd_addr;
    wire [9*128-1:0] wdata_data;
    wire [9*16-1:0]  wdata_we;
    wire [127:0] rdata_data;
    wire [5:0]   in_flight;
    wire         ar_valid, r_ready, aw_valid, w_valid, w_last, b_ready;
    wire [31:0]  ar_addr, aw_addr;
    wire [NLW-1:0] ar_id;
    wire [63:0]  w_data;
    wire [7:0]   w_strb;
    reg          r_valid = 0, b_valid = 0;
    reg  [63:0]  r_data;
    reg  [NLW-1:0] r_id;
    wire         ar_ready, aw_ready, w_ready;

    kv_litedram #(.BASE(32'd0), .AW(AW), .C(C), .CW(CW), .NLW(NLW)) dut (
        .clk(clk), .rst(rst), .wb_adr(wb_adr), .wb_dat_w(wb_dat_w), .wb_dat_r(wb_dat_r),
        .wb_cyc(wb_cyc), .wb_stb(wb_cyc), .wb_we(wb_we), .wb_ack(wb_ack),
        .cmd_valid(cmd_valid[7:0]), .cmd_ready(cmd_ready[7:0]), .cmd_we(cmd_we[7:0]), .cmd_addr(cmd_addr[8*AW-1:0]),
        .wdata_valid(wdata_valid[7:0]), .wdata_ready(wdata_ready[7:0]),
        .wdata_data(wdata_data[8*128-1:0]), .wdata_we(wdata_we[8*16-1:0]),
        .rdata_valid(rdata_valid[7:0]), .rdata_ready(), .rdata_data(rdata_data), .in_flight(in_flight),
        .ar_valid(ar_valid), .ar_ready(ar_ready), .ar_addr(ar_addr), .ar_id(ar_id),
        .r_valid(r_valid), .r_ready(r_ready), .r_data(r_data), .r_id(r_id),
        .aw_valid(aw_valid), .aw_ready(aw_ready), .aw_addr(aw_addr),
        .w_valid(w_valid), .w_ready(w_ready), .w_data(w_data), .w_strb(w_strb), .w_last(w_last),
        .b_valid(b_valid), .b_ready(b_ready));
    sim_dram dram (
        .clk(clk), .rst(rst), .cmd_valid(cmd_valid), .cmd_ready(cmd_ready), .cmd_we(cmd_we), .cmd_addr(cmd_addr),
        .wdata_valid(wdata_valid), .wdata_ready(wdata_ready), .wdata_data(wdata_data), .wdata_we(wdata_we),
        .rdata_valid(rdata_valid), .rdata_data(rdata_data));

    // ---- the lists: contents here, time from the ninth port
    reg [31:0] ops [0:4*N-1];
    reg [31:0] want [0:N-1];
    reg [31:0] next [0:0];                     // the first node never used
    reg [31:0] res [0:N-1];
    integer now = 0;
    // lines asked for, in order: address, id, time of the last beat
    reg [31:0] la [0:31];
    reg [NLW-1:0] li [0:31];
    integer    lt [0:31];
    reg [4:0]  lq_t = 0, lq_c = 0, lq_r = 0, lq_h = 0;     // asked, sent as commands, read, given to S2
    reg [1:0]  cb = 0, rb = 0;                 // beat of the command, of the data
    reg [2:0]  gb = 0;                         // beat given
    integer    lnext = 0;
    // lines of results: taken, commands sent, data sent, answered
    reg [31:0] wa [0:7];
    reg [31:0] wcur;                           // where the data go that come now
    integer    wt [0:7];
    reg [2:0]  wq_t = 0, wq_c = 0, wq_d = 0, wq_h = 0;
    reg [1:0]  wcb = 0, wdb = 0;
    reg        won = 0;                        // the address is here, data to come
    integer    wn = 0, i;
    wire [2:0] wq_n = wq_t - wq_h;
    wire [4:0] lq_n = lq_t - lq_h;
    assign ar_ready = lq_n < 5'd30;
    assign aw_ready = !won && wq_n < WQ;
    assign w_ready = won || (aw_valid && aw_ready);
    // a line's four commands stay together
    wire       lread = lq_c != lq_t && !(wq_c != wq_t && cb == 0);
    wire       wl = wq_c != wq_t && !lread;
    wire [31:0] wcurn = aw_valid && aw_ready ? aw_addr - 32'h20000000 : wcur;
    assign cmd_valid[8] = lread || wl;
    assign cmd_we[8] = !lread;
    assign cmd_addr[8*AW +: AW] = lread ? LISTU + la[lq_c][31:4] + cb : RESU + wa[wq_c][31:4] + wcb;
    assign wdata_valid[8] = wq_d != wq_t;
    assign wdata_data[8*128 +: 128] = 128'd0;
    assign wdata_we[8*16 +: 16] = 16'hffff;
    wire       give = lq_h != lq_r && (gb != 0 || (now >= lt[lq_h] + LLAT && now >= lnext));
    always @(posedge clk) begin
        now <= now + 1;
        if (ar_valid && ar_ready) begin la[lq_t] <= ar_addr - 32'h10000000; li[lq_t] <= ar_id; lq_t <= lq_t + 1; end
        if (lread && cmd_ready[8]) begin cb <= cb + 1; if (cb == 3) lq_c <= lq_c + 1; end
        if (rdata_valid[8]) begin
            rb <= rb + 1;
            if (rb == 3) begin lt[lq_r] <= now; lq_r <= lq_r + 1; end
        end
        r_valid <= give;
        if (give) begin
            r_id <= li[lq_h];
            r_data <= {ops[la[lq_h] / 4 + gb * 2 + 1], ops[la[lq_h] / 4 + gb * 2]};
            if (gb == 0) lnext <= now + LGAP;
            gb <= gb + 1;
            if (gb == 7) lq_h <= lq_h + 1;
        end
        // results
        b_valid <= 1'b0;
        if (aw_valid && aw_ready) begin wcur <= wcurn; won <= 1; end
        if (w_valid && w_ready) begin
            for (i = 0; i < 2; i = i + 1)
                if (w_strb[4*i]) res[wcurn / 4 + wn * 2 + i] <= w_data[32*i +: 32];
            wn <= w_last ? 0 : wn + 1;
            if (w_last) begin won <= 0; wa[wq_t] <= wcurn; wq_t <= wq_t + 1; end
        end
        if (wl && cmd_ready[8]) begin wcb <= wcb + 1; if (wcb == 3) wq_c <= wq_c + 1; end
        if (wdata_valid[8] && wdata_ready[8]) begin
            wdb <= wdb + 1;
            if (wdb == 3) begin wt[wq_d] <= now + LLAT; wq_d <= wq_d + 1; end
        end
        if (wq_h != wq_d && now >= wt[wq_h]) begin b_valid <= 1'b1; wq_h <= wq_h + 1; end
    end

    // ---- what happens in the middle of the run
    wire [31:0] done = dut.u_kv.done[0];
    wire mid = done >= N / 8 && done < N - N / 8;
    integer t0 = -1, t1 = -1, nbeat = 0, nlist = 0, busy = 0, idle_op = 0, clash = 0, stall = 0, cy = 0, j, bad = 0, d0 = 0, d1 = 0, probes0 = 0;
    always @(posedge clk) if (!rst) begin
        if (mid && t0 < 0) begin t0 = now; d0 = done; end
        if (t0 >= 0 && t1 < 0 && done >= N - N / 8) begin t1 = now; d1 = done; end
        if (mid) begin
            cy = cy + 1;
            for (j = 0; j < 8; j = j + 1) nbeat = nbeat + (cmd_valid[j] && cmd_ready[j]);
            nlist = nlist + (cmd_valid[8] && cmd_ready[8]);
            for (j = 0; j < C; j = j + 1) busy = busy + dut.u_kv.cv[j];
            idle_op = idle_op + (dut.u_kv.c_free_any && dut.u_kv.rq_empty);
            clash = clash + (dut.u_kv.c_free_any && !dut.u_kv.rq_empty && dut.u_kv.s_clash);
            stall = stall + (dut.d_req && !dut.d_ready);
        end
    end

    task wr(input [7:0] off, input [31:0] v); begin
        @(posedge clk); wb_adr <= off >> 2; wb_dat_w <= v; wb_we <= 1; wb_cyc <= 1;
        @(posedge clk); while (!wb_ack) @(posedge clk);
        wb_cyc <= 0; wb_we <= 0;
    end endtask
    reg [8*200-1:0] dir;
    initial begin
        if (!$value$plusargs("dir=%s", dir)) $finish;
        #1;
        $readmemh({dir, "/bank0.hex"}, dram.mem);
        $readmemh({dir, "/bank1.hex"}, dram.mem_1);
        $readmemh({dir, "/bank2.hex"}, dram.mem_2);
        $readmemh({dir, "/bank3.hex"}, dram.mem_3);
        $readmemh({dir, "/bank4.hex"}, dram.mem_4);
        $readmemh({dir, "/bank5.hex"}, dram.mem_5);
        $readmemh({dir, "/bank6.hex"}, dram.mem_6);
        $readmemh({dir, "/bank7.hex"}, dram.mem_7);
        $readmemh({dir, "/ops.hex"}, ops);
        $readmemh({dir, "/want.hex"}, want);
        $readmemh({dir, "/next.hex"}, next);
        repeat (10) @(posedge clk);
        rst <= 0;
        repeat (100) @(posedge clk);
        wr(8'h00, 0);
        wr(8'h04, 32'h80000);                            // 2^17 buckets of 4 bytes
        wr(8'h08, 5 | (0 << 8) | (1 << 12) | (2 << 16));
        wr(8'h0c, 32'h1ffff);
        wr(8'h1c, next[0]);
        wr(8'h2c, 32'h50000);
        wr(8'h30, 32'h10000000);
        wr(8'h34, 32'h20000000);
        wr(8'h38, N);
        while (done != N) @(posedge clk);
        for (j = 0; j < N; j = j + 1) if (res[j] !== want[j]) begin
            bad = bad + 1;
            if (bad < 4) $display("operation %0d: %h, want %h", j, res[j], want[j]);
        end
        $display("%s C %0d cycles_x100 %0d busy_x100 %0d beats_x100 %0d lists_x100 %0d no_op_x100 %0d clash_x100 %0d stall_x100 %0d total %0d wrong %0d",
                 bad ? "FAIL" : "PASS", C, (t1 - t0) * 100 / (d1 - d0), busy * 100 / cy, nbeat * 100 / (d1 - d0), nlist * 100 / (d1 - d0),
                 idle_op * 100 / cy, clash * 100 / cy, stall * 100 / cy, now, bad);
        $finish;
    end
    initial begin #200000000 $display("FAIL no end: %0d done", done); $finish; end
endmodule
