// SPDX-License-Identifier: Apache-2.0
// How fast is the board's S2 when its lists really go through the CPU's coherent
// DMA port? The generated NaxRiscv with its L2 (cores in an endless loop),
// rtl/board/kv_litedram.v on its DMA port, and one DRAM for both: LiteDRAM's
// controller and a DDR3 model (tools/kv-sim-dram.py), S2's table on ports 0 to 7, the
// CPU's memory bus on port 8. Operations and table as in tb/tb_kv_speed.v; every
// result is checked where it enters the DMA port.
// `NAX is the name of the generated module. Prints cycles for an operation and what
// the lists wait for. Run by tools/sweep-kv-nax.sh.
`timescale 1ns/1ps
module tb_kv_nax;
    parameter C = 16, CW = 4, N = 2048, NLW = 3;
    localparam AW = 20;
    localparam [31:0] DRAM = 32'h80000000, LIST = 32'h80c00000, RES = 32'h80e00000;
    reg clk = 0, rst = 1;
    always #10 clk = ~clk;
    integer now = 0, i, j;
    always @(posedge clk) now <= now + 1;

    // ---- the CPU's memory bus: 128 bit, to one port of the DRAM, in order
    wire awv, wv, wl, bre, arv, rre;
    wire [31:0] awa, ara;
    wire [7:0] awlen, arlen;
    wire [3:0] awi, ari;
    wire [127:0] wd;
    wire [15:0] ws;
    reg [31:0] qa [0:63]; reg [3:0] qi [0:63]; reg [7:0] ql [0:63];
    integer qn = 0, qc = 0, qh = 0, cb = 0, rb = 0;           // asked, sent, answered; beats
    reg [127:0] rf [0:255]; integer rfn = 0, rfh = 0;         // data back
    wire #1 arr = qn - qh < 16;
    reg [31:0] wa [0:63]; reg [3:0] wi [0:63]; reg [7:0] wln [0:63];
    integer wn = 0, wc = 0, wb = 0, wfull = 0, wbeats = 0, bh = 0, wdn = 0, wdh = 0, wfn = 0;
    reg [143:0] wf [0:255];
    wire #1 awr = wn - bh < 16;
    wire #1 wr = wfn - wdh < 128;
    wire bvv = bh < wfull && wbeats >= 0 && wdh >= wend[bh % 64];
    integer wend [0:63];
    // reads and writes take turns by whole bursts
    reg         turn_w = 0;
    wire        can_r = qc < qn && qc < qh + 16, can_w = wc < wfull;
    wire        do_w = wb != 0 || (cb == 0 && can_w && (turn_w || !can_r));
    wire [8:0]  cmd_valid, cmd_ready, cmd_we, wdata_valid, wdata_ready, rdata_valid;
    wire [9*AW-1:0] cmd_addr;
    wire [9*128-1:0] wdata_data;
    wire [9*16-1:0]  wdata_we;
    wire [127:0] rdata_data;
    wire [31:0] cad = do_w ? wa[wc % 64] + 16 * wb : qa[qc % 64] + 16 * cb;
    assign cmd_valid[8] = do_w ? can_w : can_r;
    assign cmd_we[8] = do_w;
    assign cmd_addr[8*AW +: AW] = cad[AW+3:4];
    assign wdata_valid[8] = wdh < wfn;
    assign {wdata_we[8*16 +: 16], wdata_data[8*128 +: 128]} = wf[wdh % 256];
    wire rvv = rfh < rfn;
    always @(posedge clk) if (!rst) begin
        if (arv && arr) begin qa[qn % 64] = ara; qi[qn % 64] = ari; ql[qn % 64] = arlen; qn = qn + 1; end
        if (cmd_valid[8] && cmd_ready[8]) begin
            if (do_w) begin
                if (wb == wln[wc % 64]) begin wb = 0; wc = wc + 1; turn_w = 0; end else wb = wb + 1;
            end else if (cb == ql[qc % 64]) begin cb = 0; qc = qc + 1; turn_w = 1; end else cb = cb + 1;
        end
        if (rvv && rre) begin
            rfh = rfh + 1;
            if (rb == ql[qh % 64]) begin rb = 0; qh = qh + 1; end else rb = rb + 1;
        end
        if (rdata_valid[8]) begin rf[rfn % 256] = rdata_data; rfn = rfn + 1; end
        if (bvv && bre) bh = bh + 1;
        if (awv && awr) begin wa[wn % 64] = awa; wi[wn % 64] = awi; wln[wn % 64] = awlen; wn = wn + 1; end
        if (wdata_valid[8] && wdata_ready[8]) wdh = wdh + 1;
        if (wv && wr) begin
            wf[wfn % 256] = {ws, wd}; wfn = wfn + 1;
            if (wl) begin wend[wfull % 64] = wfn; wfull = wfull + 1; end
        end
    end
    reg rvq = 0, bvq = 0, rlq = 0; reg [127:0] rdq; reg [3:0] riq, biq;
    always @(*) begin
        #1 rvq = rvv; rdq = rf[rfh % 256]; riq = qi[qh % 64]; rlq = rb == ql[qh % 64]; bvq = bvv; biq = wi[bh % 64];
    end

    // ---- peripheral bus: an endless loop at 0
    wire pawv, pwv, pbre, parv, prre;
    reg  pbv = 0, prv = 0;
    wire paw = pawv && pwv && !pbv, par = parv && !prv;
    always @(posedge clk) begin
        if (pbv && pbre) pbv <= 0;
        if (prv && prre) prv <= 0;
        if (paw && !rst) pbv <= 1;
        if (par && !rst) prv <= 1;
    end

    // ---- S2
    reg  [29:0]  wb_adr = 0;
    reg  [31:0]  wb_dat_w = 0;
    reg          wb_cyc = 0, wb_we = 0;
    wire         wb_ack;
    wire         ar_valid, ar_ready, r_valid, r_ready, r_last, aw_valid, aw_ready, w_valid, w_ready, w_last, b_valid, b_ready;
    wire [31:0]  ar_addr, aw_addr;
    wire [NLW-1:0] ar_id;
    wire [3:0]   r_id;
    wire [63:0]  r_data, w_data;
    wire [7:0]   w_strb;
    kv_litedram #(.BASE(DRAM), .AW(AW), .C(C), .CW(CW), .NLW(NLW)) dut (
        .clk(clk), .rst(rst), .wb_adr(wb_adr), .wb_dat_w(wb_dat_w), .wb_dat_r(),
        .wb_cyc(wb_cyc), .wb_stb(wb_cyc), .wb_we(wb_we), .wb_ack(wb_ack),
        .cmd_valid(cmd_valid[7:0]), .cmd_ready(cmd_ready[7:0]), .cmd_we(cmd_we[7:0]), .cmd_addr(cmd_addr[8*AW-1:0]),
        .wdata_valid(wdata_valid[7:0]), .wdata_ready(wdata_ready[7:0]),
        .wdata_data(wdata_data[8*128-1:0]), .wdata_we(wdata_we[8*16-1:0]),
        .rdata_valid(rdata_valid[7:0]), .rdata_ready(), .rdata_data(rdata_data), .in_flight(),
        .ar_valid(ar_valid), .ar_ready(ar_ready), .ar_addr(ar_addr), .ar_id(ar_id),
        .r_valid(r_valid), .r_ready(r_ready), .r_data(r_data), .r_id(r_id[NLW-1:0]),
        .aw_valid(aw_valid), .aw_ready(aw_ready), .aw_addr(aw_addr),
        .w_valid(w_valid), .w_ready(w_ready), .w_data(w_data), .w_strb(w_strb), .w_last(w_last),
        .b_valid(b_valid), .b_ready(b_ready));
    sim_dram dram (
        .clk(clk), .rst(rst), .cmd_valid(cmd_valid), .cmd_ready(cmd_ready), .cmd_we(cmd_we), .cmd_addr(cmd_addr),
        .wdata_valid(wdata_valid), .wdata_ready(wdata_ready), .wdata_data(wdata_data), .wdata_we(wdata_we),
        .rdata_valid(rdata_valid), .rdata_data(rdata_data));
    `NAX nax (
        .socClk(clk), .asyncReset(rst),
        .patcher_tracer_valid(), .patcher_tracer_payload(),
        .peripheral_externalInterrupts_port(32'd0),
        .pBus_awvalid(pawv), .pBus_awready(paw), .pBus_awaddr(), .pBus_awprot(),
        .pBus_wvalid(pwv), .pBus_wready(paw), .pBus_wdata(), .pBus_wstrb(),
        .pBus_bvalid(pbv), .pBus_bready(pbre), .pBus_bresp(2'd0),
        .pBus_arvalid(parv), .pBus_arready(par), .pBus_araddr(), .pBus_arprot(),
        .pBus_rvalid(prv), .pBus_rready(prre), .pBus_rdata(32'h0000006f), .pBus_rresp(2'd0),
        .mBus_awvalid(awv), .mBus_awready(awr), .mBus_awaddr(awa), .mBus_awid(awi), .mBus_awlen(awlen),
        .mBus_awsize(), .mBus_awburst(), .mBus_awallStrb(),
        .mBus_wvalid(wv), .mBus_wready(wr), .mBus_wdata(wd), .mBus_wstrb(ws), .mBus_wlast(wl),
        .mBus_bvalid(bvq), .mBus_bready(bre), .mBus_bid(biq), .mBus_bresp(2'd0),
        .mBus_arvalid(arv), .mBus_arready(arr), .mBus_araddr(ara), .mBus_arid(ari), .mBus_arlen(arlen),
        .mBus_arsize(), .mBus_arburst(),
        .mBus_rvalid(rvq), .mBus_rready(rre), .mBus_rdata(rdq), .mBus_rid(riq), .mBus_rresp(2'd0), .mBus_rlast(rlq),
        .dma_bus_awvalid(aw_valid), .dma_bus_awready(aw_ready), .dma_bus_awaddr(aw_addr), .dma_bus_awid(4'd8),
        .dma_bus_awlen(8'd7), .dma_bus_awsize(3'd3), .dma_bus_awburst(2'd1), .dma_bus_awlock(1'b0),
        .dma_bus_awcache(4'd0), .dma_bus_awprot(3'd0), .dma_bus_awqos(4'd0),
        .dma_bus_wvalid(w_valid), .dma_bus_wready(w_ready), .dma_bus_wdata(w_data), .dma_bus_wstrb(w_strb), .dma_bus_wlast(w_last),
        .dma_bus_bvalid(b_valid), .dma_bus_bready(b_ready), .dma_bus_bid(), .dma_bus_bresp(),
        .dma_bus_arvalid(ar_valid), .dma_bus_arready(ar_ready), .dma_bus_araddr(ar_addr), .dma_bus_arid({{(4-NLW){1'b1}}, ar_id}),
        .dma_bus_arlen(8'd7), .dma_bus_arsize(3'd3), .dma_bus_arburst(2'd1), .dma_bus_arlock(1'b0),
        .dma_bus_arcache(4'd0), .dma_bus_arprot(3'd0), .dma_bus_arqos(4'd0),
        .dma_bus_rvalid(r_valid), .dma_bus_rready(r_ready), .dma_bus_rid(r_id), .dma_bus_rdata(r_data), .dma_bus_rresp(), .dma_bus_rlast(r_last)
    );

    // ---- results, as they enter the port
    reg [31:0] ops [0:32767];
    reg [31:0] want [0:8191];
    reg [31:0] next [0:0];
    reg [31:0] res [0:N-1];
    reg [31:0] rl_a [0:15];
    integer rh = 0, rt = 0, rk = 0;
    always @(posedge clk) if (!rst) begin
        if (aw_valid && aw_ready) begin rl_a[rt % 16] = aw_addr - RES; rt = rt + 1; end
        if (w_valid && w_ready) begin
            for (i = 0; i < 2; i = i + 1) if (w_strb[4*i]) res[rl_a[rh % 16] / 4 + rk * 2 + i] = w_data[32*i +: 32];
            if (w_last) begin rh = rh + 1; rk = 0; end else rk = rk + 1;
        end
    end

    // ---- what happens in the middle of the run
    wire [31:0] done = dut.u_kv.done[0];
    wire mid = done >= N / 8 && done < N - N / 8;
    integer t0 = -1, t1 = -1, d0 = 0, d1 = 0, cy = 0, busy = 0, noop = 0, st_t = 0, st_l = 0, st_r = 0, nl = 0, lat = 0, fl = 0, mr = 0, mf = 0, bad = 0;
    integer lt [0:15];
    always @(posedge clk) if (!rst) begin
        if (mid && t0 < 0) begin t0 = now; d0 = done; end
        if (t0 >= 0 && t1 < 0 && done >= N - N / 8) begin t1 = now; d1 = done; end
        if (dut.d_req && dut.d_ready && dut.d_nc && !dut.d_we) lt[dut.l_slot] = now;
        if (mid) begin
            cy = cy + 1;
            for (j = 0; j < C; j = j + 1) busy = busy + dut.u_kv.cv[j];
            noop = noop + (dut.u_kv.c_free_any && dut.u_kv.rq_empty);
            if (dut.d_req && !dut.d_ready) begin
                if (!dut.d_nc) st_t = st_t + 1; else if (dut.d_we) st_r = st_r + 1; else st_l = st_l + 1;
            end
            for (j = 0; j < (1 << NLW); j = j + 1) fl = fl + dut.u_kv.l_busy[j];
            if (r_valid && r_ready && r_last) begin nl = nl + 1; lat = lat + now - lt[r_id[NLW-1:0]]; end
            mr = mr + (arv && arr);
            mf = mf + (qn - qh);
        end
    end

    task wr32(input [7:0] off, input [31:0] v); begin
        @(posedge clk); #1 wb_adr = off >> 2; wb_dat_w = v; wb_we = 1; wb_cyc = 1;
        @(posedge clk); while (!wb_ack) @(posedge clk);
        #1 wb_cyc = 0; wb_we = 0;
    end endtask
    reg [8*200-1:0] dir;
    reg [127:0] word;
    reg [19:0]  u;
    reg [16:0]  x;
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
        // the list in the DRAM: 16 bytes an operation
        for (j = 0; j < N; j = j + 1) begin
            u = LIST[23:4] + j;
            x = {u[19:10], u[6:0]};
            word = {ops[4*j+3], ops[4*j+2], ops[4*j+1], ops[4*j]};
            case (u[9:7])
            0: dram.mem[x] = word;   1: dram.mem_1[x] = word; 2: dram.mem_2[x] = word; 3: dram.mem_3[x] = word;
            4: dram.mem_4[x] = word; 5: dram.mem_5[x] = word; 6: dram.mem_6[x] = word; 7: dram.mem_7[x] = word;
            endcase
        end
        repeat (20) @(posedge clk);
        #1 rst = 0;
        repeat (3000) @(posedge clk);                    // the L2 clears its tags
        wr32(8'h00, DRAM);
        wr32(8'h04, DRAM + 32'h80000);
        wr32(8'h08, 5 | (0 << 8) | (1 << 12) | (2 << 16));
        wr32(8'h0c, 32'h1ffff);
        wr32(8'h1c, next[0]);
        wr32(8'h2c, 32'h50000);
        wr32(8'h30, LIST);
        wr32(8'h34, RES);
        wr32(8'h38, N);
        while (done != N) @(posedge clk);
        for (j = 0; j < N; j = j + 1) if (res[j] !== want[j]) begin
            bad = bad + 1;
            if (bad < 4) $display("operation %0d: %h, want %h", j, res[j], want[j]);
        end
        $display("%s C %0d lines %0d cycles_x100 %0d busy_x100 %0d no_op_x100 %0d list_lines_in_flight_x100 %0d list_latency %0d stalls_x100 table %0d list %0d result %0d cpu_bus_reads %0d in_flight_x100 %0d wrong %0d",
                 bad ? "FAIL" : "PASS", C, 1 << NLW, (t1 - t0) * 100 / (d1 - d0), busy * 100 / cy, noop * 100 / cy, fl * 100 / cy, lat / nl,
                 st_t * 100 / cy, st_l * 100 / cy, st_r * 100 / cy, mr, mf * 100 / cy, bad);
        $finish;
    end
    initial begin #3000000 $display("FAIL no end: %0d done at %0d", done, now); $finish; end
endmodule
