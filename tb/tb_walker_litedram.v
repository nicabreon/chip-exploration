// SPDX-License-Identifier: Apache-2.0
// Test of rtl/board/walker_litedram.v: a small chained hash table in a model
// of LiteDRAM's native read ports, one for each of 8 banks (each in order,
// random latency and back-pressure, shared data), GETs through the Wishbone slave with up to 16
// outstanding, each value checked against the table; then the meter. Then
// batches of several lengths through the AXI port, with a memory model that
// answers the two query arrays in any order, beat by beat, with random
// stalls; every value and the words around the value array are checked. Then
// row sums, one by one and as batches, and GETs again after them. Last,
// walk_clean's registers, its reads beside a batch, and the watched port (the
// module itself is tested in tb_walk_clean.v).
// Prints "PASS walker_litedram ..." or "FAIL ...".
`timescale 1ns/1ps
module tb_walker_litedram;
    localparam [31:0] BASE = 32'h80000000;
    localparam NB = 64, NK = 360, NQ = 400, WIN = 16;
    localparam BUCK = 0, NODE = 4096;         // word offsets: buckets, node 0 (over all 8 banks)
    reg clk = 0, rst = 1;
    always #5 clk = ~clk;

    reg  [29:0] wb_adr;
    reg  [31:0] wb_dat_w;
    wire [31:0] wb_dat_r;
    reg         wb_cyc = 0, wb_stb = 0, wb_we = 0;
    wire        wb_ack;
    wire [7:0]  cmd_valid, rdata_ready;
    reg  [7:0]  cmd_ready = 0;
    wire [199:0] cmd_addr;
    reg  [7:0]  rdata_valid = 0;
    reg [127:0] rdata_data;
    wire [7:0]  leds;
    reg         cpu_rd_issue = 0, cpu_rd_done = 0;

    wire        ar_valid, r_ready, aw_valid, w_valid, w_last, b_ready;
    wire [31:0] ar_addr, aw_addr;
    wire [2:0]  ar_id;
    wire [7:0]  ar_len;
    reg         cpu_ar = 0, cpu_aw = 0, cpu_b = 0;
    reg  [31:0] cpu_a = 0;
    wire [63:0] w_data;
    wire [7:0]  w_strb;
    reg         ar_ready = 0, r_valid = 0, aw_ready = 0, w_ready = 0, b_valid = 0;
    reg  [63:0] r_data;
    reg  [2:0]  r_id;

    walker_litedram #(.RW(10)) dut (
        .clk(clk), .rst(rst),
        .wb_adr(wb_adr), .wb_dat_w(wb_dat_w), .wb_dat_r(wb_dat_r), .wb_sel(4'hf),
        .wb_cyc(wb_cyc), .wb_stb(wb_stb), .wb_we(wb_we), .wb_ack(wb_ack),
        .cmd_valid(cmd_valid), .cmd_ready(cmd_ready), .cmd_addr(cmd_addr),
        .rdata_valid(rdata_valid), .rdata_ready(rdata_ready), .rdata_data(rdata_data),
        .cpu_rd_issue(cpu_rd_issue), .cpu_rd_done(cpu_rd_done), .leds(leds), .other_in(6'd0),
        .ar_valid(ar_valid), .ar_ready(ar_ready), .ar_addr(ar_addr), .ar_id(ar_id), .ar_len(ar_len),
        .cpu_ar(cpu_ar), .cpu_ar_addr(cpu_a), .cpu_ar_line(1'b1),
        .cpu_aw(cpu_aw), .cpu_aw_addr(cpu_a), .cpu_b(cpu_b),
        .r_valid(r_valid), .r_ready(r_ready), .r_data(r_data), .r_id(r_id),
        .aw_valid(aw_valid), .aw_ready(aw_ready), .aw_addr(aw_addr),
        .w_valid(w_valid), .w_ready(w_ready), .w_data(w_data), .w_strb(w_strb), .w_last(w_last),
        .b_valid(b_valid), .b_ready(b_ready)
    );

    // ------------------------------------------------ AXI memory model
    reg  [31:0] cm [0:4095];                    // 16 KiB at 0x90000000
    localparam [31:0] CB = 32'h90000000;
    integer rq_n [0:1], rq_beat [0:1], rq_t [0:1];
    reg [31:0] rq_a [0:7];                      // 4 bursts for each id
    integer aw_h = 0, aw_t = 0, w_n = 0, b_owed = 0, j, s, bi;
    reg [31:0] aw_q [0:7];
    initial begin rq_n[0] = 0; rq_n[1] = 0; rq_beat[0] = 0; rq_beat[1] = 0; rq_t[0] = 0; rq_t[1] = 0; end
    always @(posedge clk) begin
        ar_ready <= (rnd(0) & 3) != 0;
        aw_ready <= (rnd(0) & 3) == 0;
        w_ready <= (rnd(0) & 3) != 0;
        r_valid <= 1'b0;
        b_valid <= 1'b0;
        if (ar_valid && ar_ready && ar_id[2:1] == 1) begin
            if (ar_len != 0 || ar_addr[5:0] != 0 || ar_addr < CB || ar_addr >= CB + 16384 || cl_on[ar_id[0]]) begin
                $display("FAIL clean read %h len %0d id %0d", ar_addr, ar_len, ar_id); $finish; end
            cl_on[ar_id[0]] = 1;
            cl_t[ar_id[0]] = now + 5 + (rnd(0) & 31);
            cl_sum = cl_sum + (ar_addr - CB) / 64 + 1;
            cl_n = cl_n + 1;
        end else if (ar_valid && ar_ready) begin
            if (ar_len != 7) begin $display("FAIL batch read of %0d beats", ar_len + 1); $finish; end
            if (ar_id > 1 || ar_addr[5:0] != 0 || ar_addr < CB || ar_addr >= CB + 16384) begin
                $display("FAIL read address %h id %0d", ar_addr, ar_id); $finish; end
            if (rq_n[ar_id] == 4) begin $display("FAIL more than 4 reads of one id"); $finish; end
            if (rq_n[ar_id] == 0) rq_t[ar_id] = now + 20 + (rnd(0) & 63);
            rq_a[ar_id * 4 + rq_n[ar_id]] = ar_addr;
            rq_n[ar_id] = rq_n[ar_id] + 1;
        end
        s = rnd(0) & 1;
        if (rq_n[s] == 0 || rq_t[s] > now) s = 1 - s;
        if (rq_n[s] != 0 && rq_t[s] <= now && (rnd(0) & 7) != 0) begin
            r_valid <= 1'b1;
            r_id <= s;
            r_data <= {cm[(rq_a[s * 4] - CB) / 4 + rq_beat[s] * 2 + 1], cm[(rq_a[s * 4] - CB) / 4 + rq_beat[s] * 2]};
            rq_beat[s] = rq_beat[s] + 1;
            if (rq_beat[s] == 8) begin
                rq_beat[s] = 0;
                rq_n[s] = rq_n[s] - 1;
                for (j = 0; j < 3; j = j + 1) rq_a[s * 4 + j] = rq_a[s * 4 + j + 1];
                rq_t[s] = now + (rnd(0) & 31);
            end
        end
        else for (j = 0; j < 2; j = j + 1)
            if (cl_on[j] && cl_t[j] <= now) begin
                r_valid <= 1'b1;
                r_id <= 2 + j;
                r_data <= 64'hbad1bad1bad1bad1;
                cl_on[j] = 0;
                j = 2;
            end
        if (aw_valid && aw_ready) begin
            if (aw_addr[5:0] != 0 || aw_addr < CB || aw_addr >= CB + 16384) begin
                $display("FAIL write address %h", aw_addr); $finish; end
            aw_q[aw_t % 8] = aw_addr;
            aw_t = aw_t + 1;
        end
        // beats may come before their address: keep them until it is there
        if (w_valid && w_ready) begin
            wq_d[w_n % 64] = w_data;
            wq_s[w_n % 64] = w_strb;
            if (w_last !== (w_n % 8 == 7)) begin $display("FAIL w_last at beat %0d", w_n % 8); $finish; end
            w_n = w_n + 1;
        end
        if (aw_h < aw_t && w_n >= (aw_h + 1) * 8 && (rnd(0) & 7) == 0) begin
            for (j = 0; j < 8; j = j + 1)
                for (bi = 0; bi < 8; bi = bi + 1)
                    if (wq_s[(aw_h * 8 + j) % 64][bi])
                        cm[(aw_q[aw_h % 8] - CB) / 4 + j * 2 + bi / 4][(bi % 4) * 8 +: 8] = wq_d[(aw_h * 8 + j) % 64][bi * 8 +: 8];
            aw_h = aw_h + 1;
            b_valid <= 1'b1;
        end
    end
    reg [1:0]  cl_on = 0;                       // walk_clean: one read for each id
    integer    cl_t [0:1], cl_n = 0, cl_sum = 0;
    // clean lines a..b-1; want: how many must be read, sum of their numbers + 1
    task clean(input integer a, input integer b, input integer want, input integer sm, input integer with_batch); begin
        cl_n = 0; cl_sum = 0;
        wb_write(8'ha0, CB + a * 64);
        wb_write(8'ha4, b - a);
        if (with_batch) batch(300, 7);
        rd = 1;
        while (rd != 0) wb_read(8'ha8);
        wb_read(8'hac);
        if (rd != want || cl_n != want || cl_sum != sm) begin
            $display("FAIL clean %0d..%0d: %0d lines counted, %0d read, sum %0d, want %0d, %0d", a, b, rd, cl_n, cl_sum, want, sm);
            bad = bad + 1; end
    end endtask
    task cpu(input integer line, input rd_, input wr_); begin     // one access of the CPU
        @(posedge clk); cpu_a <= CB + line * 64; cpu_ar <= rd_; cpu_aw <= wr_;
        @(posedge clk); cpu_ar <= 0; cpu_aw <= 0; cpu_b <= wr_;
        @(posedge clk); cpu_b <= 0;
    end endtask
    reg [63:0] wq_d [0:63];
    reg [7:0]  wq_s [0:63];

    // one batch of n GETs, starting at query q0 of the list
    localparam KA = 0, BA = 1024, VA = 2048;    // word offsets in cm
    integer nq, dn, last, spins;
    task batch(input integer n, input integer q0); begin
        for (i = 0; i < 1024; i = i + 1) begin
            cm[KA + i] = i < n ? qk[(q0 + i) % NQ] : 32'hdead0000 + i;
            cm[BA + i] = i < n ? qb[(q0 + i) % NQ] : 32'hffffffff;
            cm[VA + i] = 32'h5a5a0000 + i;
        end
        wb_write(8'h80, CB + KA * 4);
        wb_write(8'h84, CB + BA * 4);
        wb_write(8'h88, CB + VA * 4);
        wb_write(8'h58, 0);
        wb_write(8'h8c, n);
        dn = 0; last = 0; spins = 0;
        while (dn < n) begin
            wb_read(8'h90); dn = rd;
            // values counted as done must be in memory already
            for (i = last; i < dn; i = i + 1)
                if (cm[VA + i] !== qv[(q0 + i) % NQ]) begin
                    if (bad < 5) $display("FAIL batch %0d GET %0d: got %h want %h", n, i, cm[VA + i], qv[(q0 + i) % NQ]);
                    bad = bad + 1;
                end
            last = dn;
            spins = spins + 1;
            if (spins > 100000) begin $display("FAIL batch %0d stuck at %0d", n, dn); $finish; end
        end
        wb_read(8'h48); cyc = rd;
        wb_read(8'h50); sum = rd;
        if (dn != n) begin $display("FAIL done count %0d of %0d", dn, n); bad = bad + 1; end
        wb_read(8'h94);
        if (rd != 0) begin $display("FAIL busy after batch %0d", n); bad = bad + 1; end
        for (i = n; i < 1024; i = i + 1)
            if (cm[VA + i] !== 32'h5a5a0000 + i) begin
                if (bad < 5) $display("FAIL batch %0d wrote past the end at %0d", n, i);
                bad = bad + 1;
            end
    end endtask

    // ------------------------------------------------ DRAM model
    reg [31:0] mem [0:16383];
    // each bank serves its port in order; a new row costs more; the banks work
    // at the same time but only one answers in a cycle
    reg [24:0] pend_a [0:255];                  // 32 for each bank
    integer    ph [0:7], pt [0:7], free [0:7];  // free: when the bank can start the next
    integer    done_at [0:255];
    reg [14:0] row [0:7];
    integer    now = 0, max_fly = 0, fly = 0, max_banks = 0, nb, i, c, x, pick;
    reg [24:0] ca;
    initial for (c = 0; c < 8; c = c + 1) begin ph[c] = 0; pt[c] = 0; free[c] = 0; row[c] = 0; end
    reg [31:0] seed = 32'h1234567;
    function [31:0] rnd; input dummy; begin
        seed = seed ^ (seed << 13); seed = seed ^ (seed >> 17); seed = seed ^ (seed << 5);
        rnd = seed;
    end endfunction
    always @(posedge clk) begin
        now <= now + 1;
        cmd_ready <= rnd(0) | rnd(0);
        rdata_valid <= 8'd0;
        rdata_data <= {4{32'hbad0bad0}};
        nb = 0;
        for (c = 0; c < 8; c = c + 1) begin
            if (cmd_valid[c] && cmd_ready[c]) begin
                ca = cmd_addr[c*25 +: 25];
                if (ca[9:7] != c) begin $display("FAIL address %h at the port of bank %0d", ca, c); $finish; end
                if (pt[c] - ph[c] == 32) begin $display("FAIL more than 32 reads in bank %0d", c); $finish; end
                x = c * 32 + pt[c] % 32;
                pend_a[x] = ca;
                if (free[c] < now) free[c] = now;
                free[c] = free[c] + (ca[24:10] == row[c] ? 2 : 7);
                row[c] = ca[24:10];
                done_at[x] = free[c] + 10 + (rnd(0) & 3);
                pt[c] = pt[c] + 1;
                fly = fly + 1;
            end
            if (pt[c] != ph[c]) nb = nb + 1;
        end
        if (fly > max_fly) max_fly = fly;
        if (nb > max_banks) max_banks = nb;
        pick = rnd(0) & 7;
        for (c = 0; c < 8; c = c + 1) begin
            x = (pick + c) & 7;
            if (rdata_valid_n == 0 && ph[x] != pt[x] && done_at[x * 32 + ph[x] % 32] <= now) begin
                rdata_valid_n = 1;
                rdata_valid <= 8'd1 << x;
                ca = pend_a[x * 32 + ph[x] % 32];
                rdata_data <= {mem[ca * 4 + 3], mem[ca * 4 + 2], mem[ca * 4 + 1], mem[ca * 4]};
                ph[x] = ph[x] + 1;
                fly = fly - 1;
            end
        end
        rdata_valid_n = 0;
    end
    integer rdata_valid_n = 0;

    // ------------------------------------------------ Wishbone master
    task wb_write(input [7:0] off, input [31:0] v); begin
        @(posedge clk);
        wb_adr <= off >> 2; wb_dat_w <= v; wb_we <= 1; wb_cyc <= 1; wb_stb <= 1;
        @(posedge clk);
        while (!wb_ack) @(posedge clk);
        wb_cyc <= 0; wb_stb <= 0; wb_we <= 0;
    end endtask
    reg [31:0] rd;
    task wb_read(input [7:0] off); begin
        @(posedge clk);
        wb_adr <= off >> 2; wb_we <= 0; wb_cyc <= 1; wb_stb <= 1;
        @(posedge clk);
        while (!wb_ack) @(posedge clk);
        rd = wb_dat_r;
        wb_cyc <= 0; wb_stb <= 0;
    end endtask

    // ------------------------------------------------ table and queries
    reg [31:0] key [0:NK-1], val [0:NK-1], qk [0:NQ-1], qb [0:NQ-1], qv [0:NQ-1];
    integer k, q, b, issued, got, bad, probes_sw, p, n400, s400, rcyc, rsum;
    reg [31:0] tag, v, cyc, sum;
    initial begin
        for (i = 0; i < 16384; i = i + 1) mem[i] = i < BUCK + NB ? 0 : (i + 1) * 32'h9e3779b1;    // junk outside the table
        for (k = 0; k < NK; k = k + 1) begin
            key[k] = rnd(0) | 1;
            val[k] = rnd(0);
            b = key[k] % NB;
            mem[NODE + k * 8 + 0] = key[k];
            mem[NODE + k * 8 + 1] = val[k];
            mem[NODE + k * 8 + 2] = mem[BUCK + b];
            mem[BUCK + b] = k + 1;
        end
        probes_sw = 0;
        for (q = 0; q < NQ; q = q + 1) begin
            if (q % 7 == 3) qk[q] = rnd(0) & ~32'd1;           // absent: even keys
            else qk[q] = key[rnd(0) % NK];
            qb[q] = qk[q] % NB;
            qv[q] = 0;
            p = mem[BUCK + qb[q]];
            while (p != 0) begin
                probes_sw = probes_sw + 1;
                if (mem[NODE + (p - 1) * 8] == qk[q]) begin
                    qv[q] = mem[NODE + (p - 1) * 8 + 1];
                    p = 0;
                end else
                    p = mem[NODE + (p - 1) * 8 + 2];
            end
        end
        repeat (4) @(posedge clk);
        rst <= 0;
        wb_write(8'h00, BASE + BUCK * 4);
        wb_write(8'h04, BASE + NODE * 4);
        wb_write(8'h08, 5 | (0 << 8) | (1 << 12) | (2 << 16));
        wb_write(8'h58, 0);
        issued = 0; got = 0; bad = 0;
        while (got < NQ) begin
            while (issued < NQ && issued - got < WIN) begin
                wb_write(8'h10, qk[issued]);
                wb_write(8'h14, qb[issued]);
                issued = issued + 1;
            end
            wb_read(8'h20); tag = rd;
            wb_read(8'h24); v = rd;
            if (tag >= NQ || v !== qv[tag]) begin
                if (bad < 5) $display("FAIL GET %0d: got %h want %h", tag, v, qv[tag]);
                bad = bad + 1;
            end
            got = got + 1;
        end
        wb_read(8'h28);
        if (rd != probes_sw) begin
            $display("FAIL probes %0d, want %0d", rd, probes_sw); bad = bad + 1;
        end
        wb_read(8'h40);
        if (rd != 0) begin $display("FAIL walker in flight %0d at the end", rd); bad = bad + 1; end
        wb_read(8'h48); cyc = rd;
        wb_read(8'h50); sum = rd;
        if (bad == 0)
            $display("PASS walker_litedram: %0d GETs, %0d nodes, %0d cycles, average in flight %0d.%02d (meter), at most %0d in %0d banks",
                     NQ, probes_sw, cyc, sum / cyc, (sum % cyc) * 100 / cyc, max_fly, max_banks);
        nq = 0;
        for (q = 1; q <= 40; q = q + 1) begin batch(q, q * 37); nq = nq + q; end
        // the core's own GETs still work between batches (tags go on)
        wb_write(8'h10, qk[5]); wb_write(8'h14, qb[5]);
        wb_read(8'h20);
        if (rd != NQ + nq) begin $display("FAIL tag %0d after batches, want %0d", rd, NQ + nq); bad = bad + 1; end
        wb_read(8'h24);
        if (rd !== qv[5]) begin $display("FAIL GET between batches"); bad = bad + 1; end
        batch(1000, 3);
        batch(1024, 11);
        batch(400, 0);
        n400 = cyc; s400 = sum;
        // row sums: 1024 rows of 16 words over the whole memory, then rows of one bank
        wb_write(8'h04, BASE);
        wb_write(8'h08, 6 | (1 << 20));
        for (k = 0; k < 2; k = k + 1) begin
            for (q = 0; q < NQ; q = q + 1) begin
                qb[q] = k == 0 ? rnd(0) % 1024 : (rnd(0) % 4) * 256 + rnd(0) % 32;
                qk[q] = rnd(0);
                qv[q] = 0;
                for (i = 0; i < 16; i = i + 1) qv[q] = qv[q] + mem[qb[q] * 16 + i];
            end
            max_fly = 0;
            for (q = 1; q <= 20; q = q + 1) batch(q, q * 41);
            batch(400, 0);
            if (k == 0) begin rcyc = cyc; rsum = sum; end
        end
        for (q = 0; q < 16; q = q + 1) wb_write(8'h14, qb[q]);
        wb_read(8'h20); tag = rd;
        for (q = 0; q < 16; q = q + 1) begin
            wb_read(8'h20);
            wb_read(8'h24);                         // the tag was read just before
        end
        wb_write(8'h14, qb[9]);
        wb_read(8'h24);
        if (rd !== qv[9]) begin $display("FAIL row sum by itself: got %h want %h", rd, qv[9]); bad = bad + 1; end
        if (bad == 0) $display("PASS row sums: 42 batches of 1 to 400 rows; 400 rows in %0d cycles, average reads in flight %0d.%02d, at most %0d",
                               rcyc, rsum / rcyc, (rsum % rcyc) * 100 / rcyc, max_fly);
        // and GETs again
        for (q = 0; q < NQ; q = q + 1) begin
            qk[q] = key[rnd(0) % NK]; qb[q] = qk[q] % NB; qv[q] = 0;
            p = mem[BUCK + qb[q]];
            while (p != 0)
                if (mem[NODE + (p - 1) * 8] == qk[q]) begin qv[q] = mem[NODE + (p - 1) * 8 + 1]; p = 0; end
                else p = mem[NODE + (p - 1) * 8 + 2];
        end
        wb_write(8'h04, BASE + NODE * 4);
        wb_write(8'h08, 5 | (0 << 8) | (1 << 12) | (2 << 16));
        batch(200, 0);
        clean(10, 50, 40, 1220, 0);                 // no region yet: every line
        clean(0, 256, 256, 32896, 1);
        wb_write(8'hb0, CB);
        clean(0, 256, 256, 32896, 1);               // the bits start as set
        clean(0, 256, 0, 0, 0);
        cpu(3, 1, 0); cpu(200, 1, 0); cpu(77, 1, 0); cpu(77, 0, 1);
        clean(0, 256, 2, 4 + 201, 1);
        if (bad == 0) $display("PASS walk_clean's registers: 6 ranges, 3 of them beside a batch");
        cyc = n400; sum = s400;
        if (bad == 0)
            $display("PASS walk_batch: 44 batches of 1 to 1024 GETs; 400 GETs in %0d cycles, average in flight %0d.%02d (meter)",
                     cyc, sum / cyc, (sum % cyc) * 100 / cyc);
        else
            $display("FAIL walker_litedram: %0d errors", bad);
        $finish;
    end
    initial begin #3000000; $display("FAIL timeout"); $finish; end
endmodule
