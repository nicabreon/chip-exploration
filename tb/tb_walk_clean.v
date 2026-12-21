// SPDX-License-Identifier: Apache-2.0
// Test of rtl/board/walk_clean.v against a random model of a write-back
// cache, a coherence hub and DRAM, one version number for each line.
// In each round the CPU writes, reads and evicts lines at random, then the
// module is asked to clean a random range; the moment it says it is done,
// DRAM must hold the newest version of every line of the range. Meanwhile the
// CPU goes on reading everywhere and writing outside the range, so lines are
// fetched and written back at every point of the scan. The region has 64
// lines, 32 more lie outside it. Whole lines are read into the cache in a
// state that lets it write later without a word to anyone, as Rocket's does.
// Every tenth round the CPU instead writes the whole region in order, as when a
// table is built; then the module must read exactly the lines still cached, and
// none when asked again at once.
// With the parameter HUB_UPGRADE = 1 the CPU may write to a line it holds shared
// without a memory read, as with NaxRiscv's hub.
// Writes are answered in order, as LiteDRAM does; +anyorder answers them in any
// order, which the module does not support (it counts answers).
// +seed=N picks another random run, +rounds=N its length (default 300),
// +stop ends at the first error, +short cleans a few lines at a time only.
// Prints "PASS walk_clean ..." or "FAIL ...".
`timescale 1ns/1ps
module tb_walk_clean;
    parameter HUB_UPGRADE = 0, UPGRADE = HUB_UPGRADE;
    localparam RW = 6, NL = 96;                 // lines 0..63 are the region
    localparam [31:0] BASE = 32'h80400a00;      // not a multiple of the region's 4 KiB
    reg clk = 0, rst = 1;
    always #5 clk = ~clk;

    reg         cfg_we = 0;
    reg  [2:0]  cfg_reg;
    reg  [31:0] cfg_wdata;
    wire [31:0] todo, reads;
    reg         m_ar = 0, m_ar_line = 0, m_aw = 0, m_b = 0;
    reg  [31:0] m_ar_addr, m_aw_addr;
    wire        ar_valid;
    reg         ar_ready = 0, r_valid = 0;
    wire [31:0] ar_addr;
    wire [2:0]  ar_id;
    reg  [2:0]  r_id;
    walk_clean #(.RW(RW), .UPGRADE(UPGRADE)) dut (
        .clk(clk), .rst(rst), .cfg_we(cfg_we), .cfg_reg(cfg_reg), .cfg_wdata(cfg_wdata),
        .todo(todo), .reads(reads),
        .m_ar(m_ar), .m_ar_addr(m_ar_addr), .m_ar_line(m_ar_line),
        .m_aw(m_aw), .m_aw_addr(m_aw_addr), .m_b(m_b),
        .ar_valid(ar_valid), .ar_ready(ar_ready), .ar_addr(ar_addr), .ar_id(ar_id),
        .r_valid(r_valid), .r_id(r_id)
    );

    reg [31:0] seed = 32'h2468ace1;
    function [31:0] rnd; input dummy; begin
        seed = seed ^ (seed << 13); seed = seed ^ (seed >> 17); seed = seed ^ (seed << 5);
        rnd = seed;
    end endfunction

    // ------------------------------------------------ cache, hub, DRAM
    localparam IDLE = 0, FILL = 1, WB = 2, PROBE = 3, GET = 4, PWB = 5, ANSWER = 6;
    integer newest [0:NL-1], dram [0:NL-1], moving [0:NL-1], t [0:NL-1], ph [0:NL-1];
    reg [1:0] st [0:NL-1];                      // 0 not cached, 1 shared, 2 may write
    reg       dirty [0:NL-1], want_w [0:NL-1], asked [0:NL-1];
    reg [2:0] id [0:NL-1];
    integer   now = 0, i, l, o, k, cached, lo = 0, hi = 0, filling;
    integer   nb = 0, w_t = 0, w_h = 0, wn [0:NL-1];     // writes sent, answered, number of a line's
    reg       anyorder = 0;
    reg       building = 0, writes = 0, reads_on = 0, ar_used, aw_used, b_used, r_used;
    initial for (i = 0; i < NL; i = i + 1) begin
        newest[i] = 0; dram[i] = 0; ph[i] = IDLE; st[i] = 0; dirty[i] = 0; asked[i] = 0; t[i] = 0; want_w[i] = 0;
    end
    function [31:0] adr(input integer n); adr = BASE + n * 64; endfunction
    always @(posedge clk) begin
        now = now + 1;
        m_ar <= 0; m_aw <= 0; m_b <= 0; r_valid <= 0;
        m_ar_line <= rnd(0); m_ar_addr <= adr(rnd(0) % NL); m_aw_addr <= adr(rnd(0) % NL);   // junk without a handshake
        ar_ready <= rnd(0);
        ar_used = 0; aw_used = 0; b_used = 0; r_used = 0;
        if (ar_valid && ar_ready) begin
            l = (ar_addr - BASE) / 64;
            if (ar_addr[5:0] != 0 || l < lo || l >= hi || ar_id[2:1] != 1 || asked[l]) begin
                $display("FAIL read of %h id %0d", ar_addr, ar_id); $finish; end
            asked[l] = 1; id[l] = ar_id;
        end
        // what is under way; the hub does one thing at a time for a line
        o = rnd(0) % NL; cached = 0; filling = 0;
        for (i = 0; i < NL; i = i + 1) begin
            l = (i + o) % NL;
            if (st[l] != 0) cached = cached + 1;
            case (ph[l])
            IDLE: if (asked[l]) begin ph[l] = PROBE; t[l] = now + 2 + rnd(0) % 6; end
            FILL: if (now >= t[l]) begin
                st[l] = 2; ph[l] = IDLE;
                if (want_w[l]) begin newest[l] = newest[l] + 1; dirty[l] = 1; end
            end
            WB, PWB: if (now >= t[l] && !b_used && (anyorder || wn[l] == w_h)) begin
                b_used = 1; w_h = w_h + 1; m_b <= 1; dram[l] = moving[l];
                ph[l] = ph[l] == WB ? IDLE : GET;
            end
            PROBE: if (now >= t[l]) begin
                if (!dirty[l]) begin ph[l] = GET; if (st[l] == 2) st[l] = 1; end
                else if (!aw_used) begin
                    aw_used = 1; m_aw <= 1; m_aw_addr <= adr(l);
                    moving[l] = newest[l]; dirty[l] = 0; st[l] = 1;
                    wn[l] = w_t; w_t = w_t + 1;
                    ph[l] = PWB; t[l] = now + 2 + rnd(0) % 30;
                end
            end
            GET: if (!ar_used) begin
                ar_used = 1; m_ar <= 1; m_ar_line <= 0; m_ar_addr <= adr(l);
                ph[l] = ANSWER; t[l] = now + 4 + rnd(0) % 12;
            end
            ANSWER: if (now >= t[l] && !r_used) begin
                r_used = 1; r_valid <= 1; r_id <= id[l]; asked[l] = 0; ph[l] = IDLE;
            end
            endcase
            if (ph[l] == FILL) filling = filling + 1;
        end
        if (building && nb < (1 << RW) && ph[nb] == IDLE && filling < 8 && (st[nb] == 2 || (HUB_UPGRADE != 0 && st[nb] == 1) || !ar_used)) begin
            if (st[nb] == 2 || (HUB_UPGRADE != 0 && st[nb] == 1)) begin newest[nb] = newest[nb] + 1; dirty[nb] = 1; st[nb] = 2; end
            else begin
                ar_used = 1; m_ar <= 1; m_ar_line <= 1; m_ar_addr <= adr(nb);
                ph[nb] = FILL; want_w[nb] = 1; t[nb] = now + 3 + rnd(0) % 20;
            end
            nb = nb + 1;
        end
        // the CPU: up to four things a cycle
        for (k = 0; k < 4; k = k + 1) begin
            l = rnd(0) % NL;
            if (ph[l] == IDLE) case (rnd(0) & 3)
            0: if (writes && (l < lo || l >= hi)) begin                         // write
                if (st[l] == 2 || (HUB_UPGRADE != 0 && st[l] == 1)) begin newest[l] = newest[l] + 1; dirty[l] = 1; st[l] = 2; end
                else if (!ar_used && filling < 8 && !asked[l]) begin
                    ar_used = 1; m_ar <= 1; m_ar_line <= 1; m_ar_addr <= adr(l) + (rnd(0) & 48);
                    ph[l] = FILL; want_w[l] = 1; t[l] = now + 3 + rnd(0) % 20;
                end
            end
            1: if (reads_on && st[l] == 0 && !ar_used && filling < 8 && !asked[l]) begin   // read
                ar_used = 1; m_ar <= 1; m_ar_line <= 1; m_ar_addr <= adr(l) + (rnd(0) & 48);
                ph[l] = FILL; want_w[l] = 0; t[l] = now + 3 + rnd(0) % 20;
            end
            default: if (cached > 24 && st[l] != 0) begin                       // evict
                if (!dirty[l]) st[l] = 0;
                else if (!aw_used) begin
                    aw_used = 1; m_aw <= 1; m_aw_addr <= adr(l);
                    moving[l] = newest[l]; dirty[l] = 0; st[l] = 0;
                    wn[l] = w_t; w_t = w_t + 1;
                    ph[l] = WB; t[l] = now + 2 + rnd(0) % 60;
                end
            end
            endcase
        end
    end

    // ------------------------------------------------ rounds
    task cfg(input [2:0] a, input [31:0] v); begin
        @(posedge clk); cfg_we <= 1; cfg_reg <= a; cfg_wdata <= v;
        @(posedge clk); cfg_we <= 0;
    end endtask
    integer r, rounds, n, spins, all_lines, all_reads, in_lines, in_reads, dirty_lines, a, b, bad, built, want, reads_1;
    initial begin
        if (!$value$plusargs("rounds=%d", rounds)) rounds = 300;
        anyorder = $test$plusargs("anyorder");
        if ($value$plusargs("seed=%d", r)) seed = seed + r * 32'h9e3779b1;
        all_lines = 0; all_reads = 0; in_lines = 0; in_reads = 0; dirty_lines = 0; bad = 0; built = 0;
        repeat (4) @(posedge clk);
        rst <= 0;
        for (r = 0; r < rounds; r = r + 1) begin
            // the first rounds have no region; then one is set while lines are dirty
            writes = 1; reads_on = 1; lo = 0; hi = 0;
            repeat (20 + rnd(0) % 300) @(posedge clk);
            if (r % 30 == 9) begin              // and cleaned at once, while the cache keeps its dirty lines
                writes = 0; reads_on = 0;
                cfg(3'd4, BASE);
            end else repeat (rnd(0) % 100) @(posedge clk);
            a = rnd(0) % NL; b = rnd(0) % NL;
            if (r % 3 == 0) begin a = 0; b = (1 << RW) - 1; end                 // the whole region
            if (r % 3 == 1 || ($test$plusargs("short") && r % 30 != 9)) b = a + rnd(0) % 3 < NL ? a + rnd(0) % 3 : a;       // a few lines
            if (b >= NL) b = NL - 1;
            lo = a < b ? a : b; hi = (a < b ? b : a) + 1;
            want = -1;
            if (r > 10 && r % 10 == 5) begin
                lo = 0; hi = 1 << RW;
                writes = 0; reads_on = 0;
                #1 nb = 0; building = 1;
                n = 0;
                while (n < 3) begin             // quiet for three cycles
                    @(posedge clk); #1 n = n + 1;
                    if (nb < (1 << RW) || cached > 24) n = 0;
                    for (a = 0; a < NL; a = a + 1) if (ph[a] != IDLE) n = 0;
                end
                building = 0; want = 0; built = built + 1;
                for (n = lo; n < hi; n = n + 1) if (st[n] != 0) want = want + 1;
            end
            // fence: the writes of the range are in the cache; write-backs may be under way
            #1 filling = 1;
            while (filling != 0) begin
                @(posedge clk); #1 filling = 0;
                for (n = lo; n < hi; n = n + 1) if (ph[n] == FILL) filling = 1;
            end
            for (n = lo; n < hi; n = n + 1) if (dirty[n]) dirty_lines = dirty_lines + 1;
            cfg(3'd0, adr(lo));
            cfg(3'd1, hi - lo);
            @(posedge clk); #1;
            spins = 0;
            while (todo != 0) begin
                @(posedge clk); #1 spins = spins + 1;
                if (spins > 200000) begin $display("FAIL round %0d stuck, %0d to do", r, todo); $finish; end
            end
            for (n = lo; n < hi; n = n + 1) if (dram[n] != newest[n]) begin
                if (bad < 5) $display("FAIL round %0d line %0d: DRAM has version %0d of %0d", r, n, dram[n], newest[n]);
                bad = bad + 1;
            end
            if (want >= 0 && reads != want) begin
                if (bad < 5) $display("FAIL round %0d: %0d lines read, %0d were cached", r, reads, want);
                bad = bad + 1;
            end
            if (want >= 0) begin
                cfg(3'd1, hi - lo);
                @(posedge clk); #1;
                while (todo != 0) begin @(posedge clk); #1; end
                if (reads != (UPGRADE != 0 ? want : 0)) begin
                    if (bad < 5) $display("FAIL round %0d: %0d lines read again", r, reads);
                    bad = bad + 1;
                end
                reads_1 = want;
                // write again to lines just cleaned, which the cache still holds
                for (n = lo; n < hi; n = n + 1) if (HUB_UPGRADE != 0 && st[n] != 0 && ph[n] == IDLE && rnd(0) % 4 == 0) begin
                    newest[n] = newest[n] + 1; dirty[n] = 1; st[n] = 2;
                end
                cfg(3'd1, hi - lo);
                @(posedge clk); #1;
                while (todo != 0) begin @(posedge clk); #1; end
                for (n = lo; n < hi; n = n + 1) if (dram[n] != newest[n]) begin
                    if (bad < 5) $display("FAIL round %0d line %0d: written after a clean, DRAM has version %0d of %0d", r, n, dram[n], newest[n]);
                    bad = bad + 1;
                end
            end
            if (want >= 0) begin in_lines = in_lines + hi - lo; in_reads = in_reads + reads_1; end
            all_lines = all_lines + hi - lo;
            if (bad != 0 && $test$plusargs("stop")) $finish;
            all_reads = all_reads + reads;
        end
        if (bad == 0)
            $display("PASS walk_clean: %0d ranges, %0d lines, %0d dirty, all in DRAM; after %0d builds %0d of %0d lines read",
                     r, all_lines, dirty_lines, built, in_reads, in_lines);
        $finish;
    end
    initial begin #100000000; $display("FAIL timeout"); $finish; end
endmodule
