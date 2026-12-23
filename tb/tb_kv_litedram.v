// SPDX-License-Identifier: Apache-2.0
// Test of rtl/board/kv_litedram.v, the walker that owns its table (S2) on the
// board: random GETs, PUTs and DELETEs through the Wishbone slave, up to 16
// outstanding, and in batches through both sets of registers, every result compared with a plain model of a
// key-value store. The memories are models of
// - LiteDRAM's native ports, one for each of 8 banks: each in order, random
//   latency and back-pressure, one answer a cycle. A write's data are taken when
//   the model chooses, from the cycle after its command, whether they are there
//   or not (as LiteDRAM does); it is an error if they are not;
// - an AXI memory for the lists: lines read in any order, beat by beat, with
//   stalls; a write is in memory only just before its answer.
// At the end the table in DRAM is walked and compared with the model, and the
// memory around it must be unchanged. With FS = 4 instead: a table that fills
// up and more freed nodes than the stack holds.
// +seed=N +rounds=N +ops=N; KEYS, NB, FS, FSW, C, CW, QA, NLW by -P.
// Prints one line, "PASS ..." or "FAIL ...".
`timescale 1ns/1ps
module tb_kv_litedram;
    parameter KEYS = 200, NB = 64, FS = 1024, FSW = 10, C = 8, CW = 3, QA = 4, NLW = 2;
    localparam [31:0] BASE = 32'h80000000, CB = 32'h90000000;
    localparam BUCK = 1024, NODE = 4096, N = 500;     // word offsets: buckets, node 0
    localparam LIST = 64, RESL = 3072;                // word offsets in the AXI memory, set 1: 4096 on
    reg clk = 0, rst = 1;
    always #5 clk = ~clk;
    integer sd = 1, rounds = 12, ops = N, bad = 0;
    reg [31:0] seed;
    function [31:0] rnd; input dummy; begin
        seed = seed ^ (seed << 13); seed = seed ^ (seed >> 17); seed = seed ^ (seed << 5);
        rnd = seed;
    end endfunction
    task fail; begin $display("FAIL kv_litedram at %0t, seed %0d", $time, sd); $finish; #1; end endtask

    reg  [29:0] wb_adr;
    reg  [31:0] wb_dat_w;
    wire [31:0] wb_dat_r;
    reg         wb_cyc = 0, wb_stb = 0, wb_we = 0;
    wire        wb_ack;
    wire [7:0]  cmd_valid, cmd_we, wdata_valid, rdata_ready;
    reg  [7:0]  cmd_ready = 0, wdata_ready = 0, rdata_valid = 0;
    wire [199:0] cmd_addr;
    wire [1023:0] wdata_data;
    wire [127:0] wdata_we;
    reg  [127:0] rdata_data;
    wire [5:0]  in_flight;
    wire        ar_valid, r_ready, aw_valid, w_valid, w_last, b_ready;
    wire [31:0] ar_addr, aw_addr;
    wire [NLW-1:0] ar_id;
    wire [63:0] w_data;
    wire [7:0]  w_strb;
    reg         ar_ready = 0, r_valid = 0, aw_ready = 0, w_ready = 0, b_valid = 0;
    reg  [63:0] r_data;
    reg  [NLW-1:0] r_id;
    kv_litedram #(.C(C), .CW(CW), .FS(FS), .FSW(FSW), .QA(QA), .NLW(NLW)) dut (
        .clk(clk), .rst(rst),
        .wb_adr(wb_adr), .wb_dat_w(wb_dat_w), .wb_dat_r(wb_dat_r),
        .wb_cyc(wb_cyc), .wb_stb(wb_stb), .wb_we(wb_we), .wb_ack(wb_ack),
        .cmd_valid(cmd_valid), .cmd_ready(cmd_ready), .cmd_we(cmd_we), .cmd_addr(cmd_addr),
        .wdata_valid(wdata_valid), .wdata_ready(wdata_ready), .wdata_data(wdata_data), .wdata_we(wdata_we),
        .rdata_valid(rdata_valid), .rdata_ready(rdata_ready), .rdata_data(rdata_data),
        .in_flight(in_flight),
        .ar_valid(ar_valid), .ar_ready(ar_ready), .ar_addr(ar_addr), .ar_id(ar_id),
        .r_valid(r_valid), .r_ready(r_ready), .r_data(r_data), .r_id(r_id),
        .aw_valid(aw_valid), .aw_ready(aw_ready), .aw_addr(aw_addr),
        .w_valid(w_valid), .w_ready(w_ready), .w_data(w_data), .w_strb(w_strb), .w_last(w_last),
        .b_valid(b_valid), .b_ready(b_ready)
    );

    // ------------------------------------------------ DRAM
    reg [31:0] mem [0:16383];
    reg [25:0] pq [0:511];                      // {write, address}, 64 for each bank
    integer    pt [0:511];                      // when it may be done
    integer    ph [0:7], pn [0:7], now = 0, c, x, i, pick, one, nreads = 0, nwrites = 0, full = 0, fly = 0, slow = 0;
    reg [24:0] wa [0:7];                        // address of the write whose data come now
    reg [24:0] ca;
    initial for (c = 0; c < 8; c = c + 1) begin ph[c] = 0; pn[c] = 0; end
    always @(posedge clk) begin
        now = now + 1;
        // data of the writes chosen in the last cycle
        for (c = 0; c < 8; c = c + 1) if (wdata_ready[c]) begin
            if (!wdata_valid[c]) begin $display("bank %0d: write data taken before they are there", c); fail; end
            for (i = 0; i < 16; i = i + 1)
                if (wdata_we[c * 16 + i]) mem[wa[c] * 4 + i / 4][(i % 4) * 8 +: 8] = wdata_data[c * 128 + i * 8 +: 8];
            nwrites = nwrites + 1;
        end
        for (c = 0; c < 8; c = c + 1) if (cmd_valid[c] && cmd_ready[c]) begin
            ca = cmd_addr[c * 25 +: 25];
            if (ca[9:7] !== c || ca >= 4096) begin $display("address %h at the port of bank %0d", ca, c); fail; end
            x = c * 64 + (ph[c] + pn[c]) % 64;
            pq[x] = {cmd_we[c], ca};
            pt[x] = now + (rnd(0) % 8 == 0 ? rnd(0) & 63 : rnd(0) & 3);
            pn[c] = pn[c] + 1;
            if (pn[c] > 40) begin $display("bank %0d: %0d requests", c, pn[c]); fail; end
            if (!cmd_we[c]) fly = fly + 1;
        end
        // at most one bank answers a read, and at most one takes a write's data
        rdata_valid <= 8'd0;
        rdata_data <= {4{32'hbad0bad0}};
        wdata_ready <= 8'd0;
        one = 0;
        pick = rnd(0) & 7;
        for (i = 0; i < 8; i = i + 1) begin
            c = (pick + i) & 7;
            x = c * 64 + ph[c] % 64;
            if (pn[c] > 0 && pt[x] <= now && !one) begin
                one = 1;
                ca = pq[x][24:0];
                if (pq[x][25]) begin
                    wdata_ready <= 8'd1 << c;
                    wa[c] = ca;
                end else begin
                    rdata_valid <= 8'd1 << c;
                    rdata_data <= {mem[ca * 4 + 3], mem[ca * 4 + 2], mem[ca * 4 + 1], mem[ca * 4]};
                    nreads = nreads + 1;
                    fly = fly - 1;
                end
                ph[c] = ph[c] + 1;
                pn[c] = pn[c] - 1;
            end
        end
        if (slow > 0) slow = slow - 1;
        else if (rnd(0) % 256 == 0) slow = rnd(0) & 255;     // a stretch without a command taken
        cmd_ready <= slow > 0 ? 8'd0 : rnd(0) | rnd(0);
        if (dut.d_req && !dut.d_ready) full = full + 1;
    end

    // ------------------------------------------------ AXI memory
    reg [31:0] cm [0:8191];
    localparam NL = 1 << NLW;
    reg        l_v [0:NL-1];
    integer    l_t [0:NL-1], l_b [0:NL-1], j, s, bi;
    reg [31:0] l_a [0:NL-1];
    integer    aw_h = 0, aw_t = 0, w_cnt = 0;
    reg [31:0] aw_q [0:7];
    reg [63:0] wq_d [0:63];
    reg [7:0]  wq_s [0:63];
    initial for (j = 0; j < NL; j = j + 1) begin l_v[j] = 0; l_b[j] = 0; end
    always @(posedge clk) begin
        ar_ready <= (rnd(0) & 3) != 0;
        aw_ready <= (rnd(0) & 3) == 0;
        w_ready <= (rnd(0) & 3) != 0;
        r_valid <= 1'b0;
        b_valid <= 1'b0;
        if (ar_valid && ar_ready) begin
            if (l_v[ar_id] || ar_addr[5:0] != 0 || ar_addr < CB || ar_addr >= CB + 32768) begin
                $display("list read %h id %0d", ar_addr, ar_id); fail; end
            l_v[ar_id] = 1;
            l_b[ar_id] = 0;
            l_a[ar_id] = ar_addr - CB;
            l_t[ar_id] = now + 10 + (rnd(0) & 63);
        end
        s = rnd(0) & (NL - 1);
        for (j = 0; j < NL; j = j + 1) if (!l_v[s] || l_t[s] > now) s = (s + 1) & (NL - 1);
        if (l_v[s] && l_t[s] <= now && (rnd(0) & 7) != 0) begin
            r_valid <= 1'b1;
            r_id <= s;
            r_data <= {cm[l_a[s] / 4 + l_b[s] * 2 + 1], cm[l_a[s] / 4 + l_b[s] * 2]};
            l_b[s] = l_b[s] + 1;
            if (l_b[s] == 8) l_v[s] = 0;
        end
        if (aw_valid && aw_ready) begin
            if (aw_addr[5:0] != 0 || aw_addr < CB || aw_addr >= CB + 32768) begin $display("result write %h", aw_addr); fail; end
            aw_q[aw_t % 8] = aw_addr - CB;
            aw_t = aw_t + 1;
        end
        if (w_valid && w_ready) begin
            wq_d[w_cnt % 64] = w_data;
            wq_s[w_cnt % 64] = w_strb;
            if (w_last !== (w_cnt % 8 == 7)) begin $display("w_last at beat %0d", w_cnt % 8); fail; end
            w_cnt = w_cnt + 1;
        end
        if (aw_h < aw_t && w_cnt >= (aw_h + 1) * 8 && (rnd(0) & 15) == 0) begin
            for (j = 0; j < 8; j = j + 1)
                for (bi = 0; bi < 8; bi = bi + 1)
                    if (wq_s[(aw_h * 8 + j) % 64][bi])
                        cm[aw_q[aw_h % 8] / 4 + j * 2 + bi / 4][(bi % 4) * 8 +: 8] = wq_d[(aw_h * 8 + j) % 64][bi * 8 +: 8];
            aw_h = aw_h + 1;
            b_valid <= 1'b1;
        end
    end

    // ------------------------------------------------ the core
    integer last = 0;                           // when it last got an answer that counts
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
    function [31:0] hash(input [31:0] k); begin
        hash = k + (k << 10); hash = hash ^ (hash >> 6);
        hash = hash + (hash << 3); hash = hash ^ (hash >> 11);
        hash = hash + (hash << 15);
    end endfunction
    function [31:0] junk(input integer a); junk = (a + 1) * 32'h9e3779b1; endfunction

    reg         have [0:KEYS-1];
    reg [31:0]  value [0:KEYS-1], want [0:N-1];
    reg [31:0]  kw, val, typ;
    integer     key, u;
    function [31:0] word(input integer k); word = 32'h1000 + k * 77; endfunction
    task draw(input integer q); begin           // the next operation, and its result
        key = rnd(0) % 4 == 0 ? rnd(0) % 5 : rnd(0) % KEYS;      // some keys often
        kw = word(key);
        u = rnd(0) & 7;
        typ = u < 3 ? 0 : u < 6 ? 1 : 2;
        val = rnd(0);
        want[q] = have[key] ? value[key] : 32'd0;
        if (typ == 1) begin have[key] = 1; value[key] = val; end
        if (typ == 2) have[key] = 0;
    end endtask
    // batches: up to two at once, one a set; the model does them in the order given
    reg [31:0] bwant [0:1023];
    integer    bn [0:1], bseen [0:1], left, turn, e, o;
    task give(input integer z); begin
        bn[z] = 1 + rnd(0) % ops;
        if (rnd(0) % 4 == 0) bn[z] = 1 + bn[z] % 20;         // short ones, too
        total = total + bn[z];
        o = z * 4096;
        for (q = 0; q < bn[z]; q = q + 1) begin
            draw(q);
            cm[o + LIST + q * 4] = typ;
            cm[o + LIST + q * 4 + 1] = kw;
            cm[o + LIST + q * 4 + 2] = val;
            cm[o + RESL + q] = ~want[q];
            bwant[z * 512 + q] = want[q];
        end
        cm[o + RESL + bn[z]] = 32'h5a5a5a5a;
        bseen[z] = 0;
        wb_write(8'h30 + z * 16, CB + (o + LIST) * 4);
        wb_write(8'h34 + z * 16, CB + (o + RESL) * 4);
        wb_write(8'h38 + z * 16, bn[z]);
    end endtask
    task look(input integer z); begin
        o = z * 4096;
        wb_read(8'h3c + z * 16);
        if (rd > bn[z]) begin $display("round %0d, set %0d: %0d of %0d done", r, z, rd, bn[z]); fail; end
        if (rd > bseen[z]) last = now;
        for (q = bseen[z]; q < rd; q = q + 1)
            if (cm[o + RESL + q] !== bwant[z * 512 + q]) begin
                $display("batch round %0d, set %0d, operation %0d: %h, want %h", r, z, q, cm[o + RESL + q], bwant[z * 512 + q]); fail; end
        bseen[z] = rd;
        if (rd == bn[z] && cm[o + RESL + bn[z]] !== 32'h5a5a5a5a) begin
            $display("batch of %0d: wrote past its end", bn[z]); fail; end
    end endtask
    task one_op(input [31:0] t, input integer k, input [31:0] v, input [31:0] w); begin
        wb_write(8'h10, word(k)); wb_write(8'h18, v); wb_write(8'h14, t);
        wb_read(8'h24);
        if (rd !== w) begin $display("operation %0d on key %0d: %h, want %h", t, k, rd, w); fail; end
        last = now;
    end endtask

    integer r, q, n, sent, got, base, seen, p, live, total = 0, k, h;
    reg [N-1:0] hit;
    initial begin
        if (!$value$plusargs("seed=%d", sd)) sd = 1;
        if (!$value$plusargs("rounds=%d", rounds)) rounds = 12;
        if (!$value$plusargs("ops=%d", ops)) ops = N;
        seed = 32'h1234567 + sd * 32'h9e3779b9;
        for (i = 0; i < 16384; i = i + 1) mem[i] = i >= BUCK && i < BUCK + NB ? 0 : junk(i);
        for (i = 0; i < 8192; i = i + 1) cm[i] = junk(i);
        for (k = 0; k < KEYS; k = k + 1) have[k] = 0;
        repeat (4) @(posedge clk);
        rst <= 0;
        wb_write(8'h00, BASE + BUCK * 4);
        wb_write(8'h04, BASE + NODE * 4);
        wb_write(8'h08, 5 | (0 << 8) | (1 << 12) | (2 << 16));
        wb_write(8'h0c, NB - 1);
        wb_write(8'h1c, 0);
        if (FS == 4) begin
            // ten nodes; freed ones beyond the fourth are lost
            wb_write(8'h2c, 10);
            for (k = 0; k < 12; k = k + 1) one_op(1, k, 100 + k, 0);
            for (k = 0; k < 12; k = k + 1) one_op(0, k, 0, k < 10 ? 100 + k : 0);
            wb_read(8'h2c); if (rd !== 2) begin $display("%0d PUTs refused, want 2", rd); fail; end
            one_op(1, 3, 777, 103);                          // a full table still changes values
            one_op(0, 3, 0, 777);
            for (k = 0; k < 6; k = k + 1) one_op(2, k, 0, k == 3 ? 777 : 100 + k);
            wb_read(8'h1c); if (rd !== 2) begin $display("%0d nodes forgotten, want 2", rd); fail; end
            for (k = 20; k < 25; k = k + 1) one_op(1, k, k, 0);
            for (k = 20; k < 25; k = k + 1) one_op(0, k, 0, k < 24 ? k : 0);
            for (k = 6; k < 10; k = k + 1) one_op(0, k, 0, 100 + k);
            wb_read(8'h2c); if (rd !== 3) begin $display("%0d PUTs refused, want 3", rd); fail; end
            $display("PASS kv_litedram: a full table and a full stack");
            $finish;
        end
        wb_write(8'h2c, KEYS);
        base = 0;
        for (r = 0; r < rounds; r = r + 1) begin
            n = 1 + rnd(0) % ops;
            total = total + n;
            if (r % 2 == 0) begin
                sent = 0; got = 0; hit = 0;
                while (got < n) begin
                    if (sent < n && sent - got < 16 && (rnd(0) & 15) != 0) begin
                        draw(sent);
                        wb_write(8'h10, kw);
                        wb_write(8'h18, val);
                        wb_write(8'h14, typ);
                        sent = sent + 1;
                    end else if (got < sent) begin
                        wb_read(8'h20); p = rd - base;
                        wb_read(8'h24);
                        if (p < 0 || p >= sent || hit[p]) begin $display("round %0d: tag %0d", r, p); fail; end
                        hit[p] = 1;
                        if (rd !== want[p]) begin $display("round %0d, operation %0d: %h, want %h", r, p, rd, want[p]); fail; end
                        got = got + 1;
                        last = now;
                    end
                end
                base = base + n;
            end else begin
                total = total - n;
                bn[0] = 0; bn[1] = 0; bseen[0] = 0; bseen[1] = 0;
                left = 2 + rnd(0) % 5;
                turn = rnd(0) & 1;
                while (left > 0 || bseen[0] < bn[0] || bseen[1] < bn[1]) begin
                    turn = 1 - turn;
                    if (bseen[turn] == bn[turn]) begin
                        if (left > 0 && rnd(0) % 4 != 0) begin give(turn); left = left - 1; end
                    end else look(turn);
                end
                base = 0;
            end
        end
        // the table itself, once the last writes are done
        repeat (400) @(posedge clk);
        if (in_flight !== 0) begin $display("%0d reads in flight at the end", in_flight); fail; end
        wb_read(8'h2c); if (rd !== 0) begin $display("%0d PUTs refused", rd); fail; end
        wb_read(8'h1c); if (rd !== 0) begin $display("%0d nodes forgotten", rd); fail; end
        live = 0;
        for (k = 0; k < KEYS; k = k + 1) begin
            h = hash(word(k)) & (NB - 1);
            p = mem[BUCK + h];
            for (i = 0; i < KEYS + 1 && p != 0 && mem[NODE + (p - 1) * 8] !== word(k); i = i + 1) p = mem[NODE + (p - 1) * 8 + 2];
            if ((p != 0) !== have[k] || (have[k] && mem[NODE + (p - 1) * 8 + 1] !== value[k])) begin
                $display("key %0d in the table at the end: %0d, want %0d", k, p != 0, have[k]); fail; end
            live = live + have[k];
        end
        for (i = 0; i < 16384; i = i + 1)
            if ((i < BUCK || i >= NODE + KEYS * 8 || (i >= BUCK + NB && i < NODE) || (i >= NODE && i % 8 > 2)) && mem[i] !== junk(i)) begin
                $display("word %0d outside the table changed", i); fail; end
        $display("PASS kv_litedram seed %0d: %0d operations, %0d reads, %0d writes, %0d keys at the end, walker refused in %0d of %0d cycles",
                 sd, total, nreads, nwrites, live, full, now);
        $finish;
    end
    initial begin
        #1000 wait (now - last > 60000);
        $display("no result for 60000 cycles");
        fail;
    end
endmodule
