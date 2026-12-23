// SPDX-License-Identifier: Apache-2.0
// The generated NaxRiscv (tools/soc_nexys_walker.py, --cpu-type naxriscv) with
// a memory and a DMA master, running bench/naxdma.c: checks on the real core
// what walk_clean.v and walk_batch.v need of its coherent DMA port.
// - an 8-byte read gets the CPU's newest data, and afterwards the line is in
//   memory, also when the CPU wrote to it again after an earlier read;
// - the same for whole lines, up to SLOTS at once with ids 8 to 15, as S2 reads its
//   list (every other round);
// - a 64-byte write is seen by the CPU although it had the line cached; the same for
//   up to four at once with ids of their own (S2 has one at a time: more made the
//   CPU slower at reading them, docs/walker-board.md).
// It also counts writes that the hub grants without reading memory (the reason
// for UPGRADE in walk_clean.v) and the most line reads in flight at once.
// With an L2 (-DL2) a line that was read need not be in memory.
// Run by tools/test-nax-dma.sh; `NAX is the name of the generated module.
`timescale 1ns/1ps
module tb_nax_dma;
    reg clk = 0, rst = 1;
    always #10 clk = ~clk;

`ifdef L2
    localparam MI = 4;                         // id bits of the memory bus
`else
    localparam MI = 2;
`endif
    // ---- memory bus: 128 bit, 1 MiB at 0x8000_0000, answers in order
    wire awv, wv, wl, bre, arv, rre;
    wire [31:0] awa, ara;
    wire [7:0] awlen, arlen;
    wire [MI-1:0] awi, ari;
    wire [127:0] wd;
    wire [15:0] ws;
    reg bv = 0, rv = 0;
    reg [MI-1:0] bi, ri;
    reg [127:0] rd;
    reg rl;
    localparam LAT = 30;
    reg [127:0] mem [0:65535];
    integer i, j;
    initial for (i = 0; i < 65536; i = i + 1) mem[i] = 0;

    // reads: a queue of requests, each with the time it may answer
    reg [31:0] qa [0:63]; reg [MI-1:0] qi [0:63]; reg [7:0] ql [0:63]; integer qt [0:63];
    integer qh = 0, qn = 0, beat = 0, now = 0, most = 0, reads = 0, writes = 0;
    // the ready signals change after the clock edge, as in a register
    wire #1 arr = qn - qh < 60;
    // writes: address and data may come in any order; one answer each
    reg [31:0] wa [0:63]; reg [MI-1:0] wi [0:63]; integer wt [0:63];
    integer wh = 0, wn = 0, wdone = 0, bh = 0, wbeat = 0;
    wire #1 awr = wn - bh < 60;
    wire #1 wr = wh < wn;
    wire [31:0] wadr = wa[wh % 64] + 16 * wbeat;
    always @(posedge clk) begin
        now <= now + 1;
        if (arv && arr) begin
            qa[qn % 64] = ara; qi[qn % 64] = ari; ql[qn % 64] = arlen; qt[qn % 64] = now + LAT;
            qn = qn + 1; reads = reads + 1;
            if (qn - qh > most) most = qn - qh;
        end
        if (rv && rre) begin
            rv <= 0;
            if (rl) begin qh = qh + 1; beat = 0; end else beat = beat + 1;
        end
        if (qh < qn && now >= qt[qh % 64] && !(rv && !rre)) begin
            rv <= 1; ri <= qi[qh % 64]; rl <= beat == ql[qh % 64];
            rd <= mem[((qa[qh % 64] >> 4) + beat) & 16'hffff];
        end
        if (awv && awr) begin wa[wn % 64] = awa; wi[wn % 64] = awi; wn = wn + 1; writes = writes + 1; end
        if (wv && wr) begin
            for (j = 0; j < 16; j = j + 1) if (ws[j]) mem[wadr[19:4]][8*j +: 8] = wd[8*j +: 8];
            if (wl) begin wt[wh % 64] = now + LAT; wh = wh + 1; wbeat = 0; end else wbeat = wbeat + 1;
        end
        if (bv && bre) begin bv <= 0; bh = bh + 1; end
        if (bh < wh && now >= wt[bh % 64] && !(bv && !bre)) begin bv <= 1; bi <= wi[bh % 64]; end
    end

    // ---- peripheral bus: program at 0, control at 0x1200_0000
    wire pawv, pwv, pbre, parv, prre;
    wire [31:0] pawa, pwd, para;
    wire [3:0] pws;
    reg pbv = 0, prv = 0;
    reg [31:0] prd;
    reg [31:0] rom [0:16383];
    reg [31:0] expect_v [0:255];
    reg [31:0] cmd = 0, done_n = 0, cmd_n = 0;
    integer last = 0;
    integer bad = 0, finished = 0, upgrades = 0, r0 = 0, m0 = 0;
    wire paw = pawv && pwv && !pbv;
    wire par = parv && !prv;
    always @(posedge clk) begin
        if (pbv && pbre) pbv <= 0;
        if (prv && prre) prv <= 0;
        if (paw && !rst) begin
            pbv <= 1;
            if (pawa[31:12] == 20'h12001) expect_v[pawa[9:2]] <= pwd;
            else if (pawa == 32'h12000000) begin cmd <= pwd; cmd_n <= cmd_n + 1; last = now; end
            else if (pawa == 32'h12000008) begin
                if (pwd != 0) begin bad = bad + 1; $display("FAIL the CPU read stale data after a DMA write: %0d lines", pwd); end
            end
            else if (pawa == 32'h1200000c) begin r0 = reads; end          // start counting
            else if (pawa == 32'h12000010) begin upgrades = pwd - (reads - r0); end  // lines written, reads seen
            else if (pawa == 32'h12000014) most = 0;
            else if (pawa == 32'h12000018) begin m0 = most; $display("line reads in flight: at most %0d", most); end
            else if (pawa == 32'h1200001c) finished = 1;
        end
        if (par && !rst) begin
            prv <= 1;
            prd <= para[31:16] == 0 ? rom[para[15:2]] : para == 32'h12000004 ? done_n : 32'h0;
        end
    end

    // ---- DMA master
    reg darv = 0, dawv = 0, dwv = 0, dwl = 0;
    reg [31:0] dara = 0, dawa = 0;
    reg [63:0] dwd = 0;
    wire darr, dawr, dwr, dbv, drv;
    wire [63:0] drd;
    reg  [3:0] dawid = 2;
    wire [3:0] dbid;
    reg        wmany = 0;
    reg  [3:0] wv4 = 0;                        // writes on their way
    integer    wfly = 0, wmost = 0;
    always @(posedge clk) if (dbv && !rst && wmany) begin
        if (dbid[3:2] != 2 || !wv4[dbid[1:0]]) begin bad = bad + 1; $display("FAIL an answer for write %0d", dbid); end
        wv4[dbid[1:0]] = 0;
        wfly = wfly - 1;
    end
    localparam N = 64;
    localparam [31:0] TABLE = 32'h80010000;
    integer l, k, got, seen = 0;
    // whole lines
`ifndef SLOTS
`define SLOTS 4
`endif
    reg        burst = 0;
    reg [3:0]  darid = 3;
    wire [3:0] drid;
    wire       drl;
    reg        lv [0:7];
    integer    ll [0:7], lb [0:7], fly = 0, fmost = 0, t0 = 0;
    initial for (i = 0; i < 8; i = i + 1) lv[i] = 0;
    always @(posedge clk) if (drv && !rst && burst) begin
        if (!lv[drid[2:0]] || !drid[3]) begin bad = bad + 1; $display("FAIL a beat for id %0d", drid); end
        if (lb[drid[2:0]] == 0 && drd[31:0] !== expect_v[ll[drid[2:0]]]) begin
            bad = bad + 1;
            if (bad < 6) $display("FAIL round %0d line %0d: the DMA burst gets %h, the CPU wrote %h", cmd_n, ll[drid[2:0]], drd[31:0], expect_v[ll[drid[2:0]]]);
        end
        if (drl !== (lb[drid[2:0]] == 7)) begin bad = bad + 1; $display("FAIL last at beat %0d", lb[drid[2:0]]); end
        lb[drid[2:0]] = lb[drid[2:0]] + 1;
        if (drl) begin lv[drid[2:0]] = 0; got = got + 1; fly = fly - 1; end
    end
    always @(posedge clk) if (drv && !rst && !burst) begin
        if (drd[31:0] !== expect_v[got]) begin
            bad = bad + 1;
            if (bad < 6) $display("FAIL round %0d line %0d: the DMA read gets %h, the CPU wrote %h", cmd_n, got, drd[31:0], expect_v[got]);
        end
        got = got + 1;
    end
    initial begin : dma
        got = 0;
        forever begin
            @(posedge clk); #1;
            if (cmd_n != seen) begin
                seen = seen + 1;
                if (cmd == 1 && !seen[0]) begin
                    got = 0;
                    burst = 1;
                    t0 = now;
                    for (l = 0; l < N; l = l + 1) begin
                        while (lv[l % `SLOTS]) begin @(posedge clk); #1; end
                        lv[l % `SLOTS] = 1; ll[l % `SLOTS] = l; lb[l % `SLOTS] = 0;
                        darv = 1; dara = TABLE + 64 * l; darid = 8 + l % `SLOTS;
                        @(negedge clk); while (!darr) @(negedge clk);
                        fly = fly + 1;
                        if (fly > fmost) fmost = fly;
                        @(posedge clk); #1; darv = 0;
                    end
                    while (got < N) @(posedge clk);
                    $display("round %0d: %0d whole lines in %0d cycles, at most %0d taken at once", seen, N, now - t0, fmost);
                    #1 burst = 0; darid = 3;
                end else if (cmd == 1) begin
                    got = 0;
                    for (l = 0; l < N; l = l + 1) begin
                        darv = 1; dara = TABLE + 64 * l;
                        @(negedge clk); while (!darr) @(negedge clk);
                        @(posedge clk); #1; darv = 0;
                    end
                    while (got < N) @(posedge clk);
`ifndef L2
                    while (bh < wn) @(posedge clk);
                    for (l = 0; l < N; l = l + 1) if (mem[16'h1000 + 4 * l][31:0] !== expect_v[l]) begin
                        bad = bad + 1;
                        if (bad < 6) $display("FAIL round %0d line %0d: memory has %h, the CPU wrote %h", cmd_n, l, mem[16'h1000 + 4 * l][31:0], expect_v[l]);
                    end
`endif
                end else if (cmd == 2) begin
                    // the second time several lines at once
                    wmany = seen[0] == 0;
                    dawid = 2;
                    t0 = now;
                    for (l = 0; l < N; l = l + 1) begin
                        if (wmany) begin
                            while (wv4[l % 4]) begin @(posedge clk); #1; end
                            wv4[l % 4] = 1; dawid = 8 + l % 4;
                            wfly = wfly + 1;
                            if (wfly > wmost) wmost = wfly;
                        end
                        dawv = 1; dawa = TABLE + 64 * l;
                        @(negedge clk); while (!dawr) @(negedge clk);
                        @(posedge clk); #1; dawv = 0;
                        for (k = 0; k < 8; k = k + 1) begin
                            dwv = 1; dwl = k == 7; dwd = 64'hd000 + 16 * l + k + 65536 * cmd_n;
                            @(negedge clk); while (!dwr) @(negedge clk);
                            @(posedge clk); #1; dwv = 0;
                        end
                        if (!wmany) begin
                            while (!dbv) @(posedge clk);
                            #1;
                        end
                    end
                    while (wv4 != 0) @(posedge clk);
                    #1 $display("round %0d: %0d lines written in %0d cycles, at most %0d at once", seen, N, now - t0, wmany ? wmost : 1);
                    wmany = 0;
                end
                done_n = done_n + 1;
            end
        end
    end

    `NAX dut (
        .socClk(clk), .asyncReset(rst),
        .patcher_tracer_valid(), .patcher_tracer_payload(),
        .peripheral_externalInterrupts_port(32'd0),
        .pBus_awvalid(pawv), .pBus_awready(paw), .pBus_awaddr(pawa), .pBus_awprot(),
        .pBus_wvalid(pwv), .pBus_wready(paw), .pBus_wdata(pwd), .pBus_wstrb(pws),
        .pBus_bvalid(pbv), .pBus_bready(pbre), .pBus_bresp(2'd0),
        .pBus_arvalid(parv), .pBus_arready(par), .pBus_araddr(para), .pBus_arprot(),
        .pBus_rvalid(prv), .pBus_rready(prre), .pBus_rdata(prd), .pBus_rresp(2'd0),
        .mBus_awvalid(awv), .mBus_awready(awr), .mBus_awaddr(awa), .mBus_awid(awi), .mBus_awlen(awlen),
        .mBus_awsize(), .mBus_awburst(), .mBus_awallStrb(),
        .mBus_wvalid(wv), .mBus_wready(wr), .mBus_wdata(wd), .mBus_wstrb(ws), .mBus_wlast(wl),
        .mBus_bvalid(bv), .mBus_bready(bre), .mBus_bid(bi), .mBus_bresp(2'd0),
        .mBus_arvalid(arv), .mBus_arready(arr), .mBus_araddr(ara), .mBus_arid(ari), .mBus_arlen(arlen),
        .mBus_arsize(), .mBus_arburst(),
        .mBus_rvalid(rv), .mBus_rready(rre), .mBus_rdata(rd), .mBus_rid(ri), .mBus_rresp(2'd0), .mBus_rlast(rl),
        .dma_bus_awvalid(dawv), .dma_bus_awready(dawr), .dma_bus_awaddr(dawa), .dma_bus_awid(dawid),
        .dma_bus_awlen(8'd7), .dma_bus_awsize(3'd3), .dma_bus_awburst(2'd1), .dma_bus_awlock(1'b0),
        .dma_bus_awcache(4'd0), .dma_bus_awprot(3'd0), .dma_bus_awqos(4'd0),
        .dma_bus_wvalid(dwv), .dma_bus_wready(dwr), .dma_bus_wdata(dwd), .dma_bus_wstrb(8'hff), .dma_bus_wlast(dwl),
        .dma_bus_bvalid(dbv), .dma_bus_bready(1'b1), .dma_bus_bid(dbid), .dma_bus_bresp(),
        .dma_bus_arvalid(darv), .dma_bus_arready(darr), .dma_bus_araddr(dara), .dma_bus_arid(darid),
        .dma_bus_arlen(burst ? 8'd7 : 8'd0), .dma_bus_arsize(3'd3), .dma_bus_arburst(2'd1), .dma_bus_arlock(1'b0),
        .dma_bus_arcache(4'd0), .dma_bus_arprot(3'd0), .dma_bus_arqos(4'd0),
        .dma_bus_rvalid(drv), .dma_bus_rready(1'b1), .dma_bus_rid(drid), .dma_bus_rdata(drd), .dma_bus_rresp(), .dma_bus_rlast(drl)
    );

    reg [8*200-1:0] romfile;
    initial begin
        if (!$value$plusargs("rom=%s", romfile)) $finish;
        $readmemh(romfile, rom);
        repeat (20) @(posedge clk);
        rst <= 0;
        // stop when nothing happens for a long time
        while (!finished && now - last < 30000) @(posedge clk);
        if (!finished) begin $display("FAIL no end after %0d cycles (%0d reads, %0d writes, %0d commands)", now, reads, writes, cmd_n); $finish; end
        $display("writes granted without a memory read: %0d of %0d", upgrades, N);
        if (bad == 0) $display("PASS nax_dma: %0d DMA commands of %0d lines, %0d cycles", cmd_n, N, now);
        $finish;
    end
endmodule
