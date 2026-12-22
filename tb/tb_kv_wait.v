// SPDX-License-Identifier: Apache-2.0
// rtl/ref/kv_walker.v against a DRAM controller that refuses requests
// (docs/structured-memory.md, step 9), without the core: random GETs, PUTs and
// DELETEs on a small table (48 keys; BUCKETS, by default 4, so that they
// collide), through the registers and in batches, compared with a plain model of a key-value store.
// Optionally with rtl/ref/walker_cache.v (LINES) and behind tb/wk_bridge.v
// (WDIV). The memory here is stricter than tb/dram_model.v:
// - it refuses at random, in stretches of 1 to 8 cycles or, one time in 16, up
//   to 400;
// - a read gives the contents at the moment it was taken (as a DRAM does), up
//   to 100 cycles later, and reads complete in any order;
// - a write is done when it is taken.
// Checked: every result; that a refused request stays as it is; and, for
// batches, that a result the walker counts as written is in memory then.
// Prints PASS or FAIL. SEED picks the run, HARD refuses about 3 cycles of 4
// instead of 1 of 4.
`timescale 1ns / 1ps
`ifndef SEED
`define SEED 1
`endif
`ifndef LINES
`define LINES 0
`endif
`ifndef LIW
`define LIW 1
`endif
`ifndef CTX
`define CTX 8
`endif
`ifndef CTXW
`define CTXW 3
`endif
`ifndef BUCKETS
`define BUCKETS 4
`endif
`ifndef ROUNDS
`define ROUNDS 24
`endif
`ifdef HARD
`define REFUSE 3
`else
`define REFUSE 1
`endif
module tb_kv_wait;
    localparam KEYS = 48, ML = 4096, N = 400;
    localparam NODES = 32'h80001000, LIST = 32'h80010000, RESL = 32'h80020000;
    reg clk = 0, rst = 1;
    always #5 clk = ~clk;
    integer seed = `SEED;
    function integer rnd(input integer n);
        rnd = $unsigned($random(seed)) % n;
    endfunction

    // ------------------------------------------------ the walker's clock
`ifdef WDIV
    reg wclk = 1'b0;
    integer wn = 0;
    always @(posedge clk) begin
        if (wn == 0) wclk = 1'b1;
        wn <= wn == `WDIV - 1 ? 0 : wn + 1;
    end
    always @(negedge clk) wclk = 1'b0;
`else
    wire wclk = clk;
`endif

    // ------------------------------------------------ connections
    reg          c_en = 0, c_we = 0;       // registers, as the core uses them
    reg  [7:0]   c_addr = 0;
    reg  [31:0]  c_wdata = 0;
    wire [31:0]  c_rdata;
    wire         c_wait;
    wire         m_req, m_we, m_nc;        // at the controller
    reg          m_ready = 0;
    wire [31:0]  m_addr;
    wire [511:0] m_wdata;
    wire [15:0]  m_wmask;
    wire [5:0]   m_id;
    reg          m_rvalid = 0;
    reg  [5:0]   m_rid;
    reg  [511:0] m_rdata;
    wire         m_posted = m_req & m_ready & m_we & m_nc;
    wire         w_en, w_we, w_wait;       // at the walker
    wire [7:0]   w_addr;
    wire [31:0]  w_wdata, w_rdata;
    wire         x_req, x_rdy, x_we, x_nc, x_posted, x_rvalid;   // below the cache
    wire [31:0]  x_addr;
    wire [511:0] x_wdata, x_rdata;
    wire [15:0]  x_wmask;
    wire [5:0]   x_id, x_rid;
    wire         k_req, k_rdy, k_we, k_nc, k_rvalid;             // above it
    wire [31:0]  k_addr;
    wire [511:0] k_wdata, k_rdata;
    wire [15:0]  k_wmask;
    wire [5:0]   k_id, k_rid;

`ifdef WDIV
    wk_bridge br (
        .rst(rst), .clk(clk), .wclk(wclk),
        .c_en(c_en), .c_we(c_we), .c_addr(c_addr), .c_wdata(c_wdata),
        .c_rdata(c_rdata), .c_wait(c_wait),
        .m_req(m_req), .m_ready(m_ready), .m_posted(m_posted), .m_we(m_we), .m_nc(m_nc),
        .m_addr(m_addr), .m_wdata(m_wdata), .m_wmask(m_wmask), .m_id(m_id),
        .m_rvalid(m_rvalid), .m_rid(m_rid), .m_rdata(m_rdata),
        .w_en(w_en), .w_we(w_we), .w_addr(w_addr), .w_wdata(w_wdata),
        .w_rdata(w_rdata), .w_wait(w_wait),
        .d_req(x_req), .d_ready(x_rdy), .d_posted(x_posted), .d_we(x_we), .d_nc(x_nc),
        .d_addr(x_addr), .d_wdata(x_wdata), .d_wmask(x_wmask), .d_id(x_id),
        .d_rvalid(x_rvalid), .d_rid(x_rid), .d_rdata(x_rdata)
    );
`else
    assign w_en = c_en;
    assign w_we = c_we;
    assign w_addr = c_addr;
    assign w_wdata = c_wdata;
    assign c_rdata = w_rdata;
    assign c_wait = w_wait;
    assign m_req = x_req;
    assign x_rdy = m_ready;
    assign x_posted = m_posted;
    assign m_we = x_we;
    assign m_nc = x_nc;
    assign m_addr = x_addr;
    assign m_wdata = x_wdata;
    assign m_wmask = x_wmask;
    assign m_id = x_id;
    assign x_rvalid = m_rvalid;
    assign x_rid = m_rid;
    assign x_rdata = m_rdata;
`endif
    kv_walker #(.C(`CTX), .CW(`CTXW)) wk (
        .clk(wclk), .rst(rst),
        .mm_en(w_en), .mm_we(w_we), .mm_addr(w_addr), .mm_wdata(w_wdata),
        .mm_rdata(w_rdata), .mm_wait(w_wait),
        .d_req(k_req), .d_ready(k_rdy), .d_we(k_we), .d_nc(k_nc), .d_addr(k_addr),
        .d_wdata(k_wdata), .d_wmask(k_wmask), .d_id(k_id), .d_posted(x_posted),
        .d_rvalid(k_rvalid), .d_rid(k_rid), .d_rdata(k_rdata)
    );
    generate if (`LINES > 0) begin : wcb
        walker_cache #(.LINES(`LINES), .IW(`LIW), .IDW(6)) wc (
            .clk(wclk), .rst(rst), .inv(1'b0),
            .w_req(k_req), .w_ready(k_rdy), .w_we(k_we), .w_nc(k_nc), .w_addr(k_addr),
            .w_wdata(k_wdata), .w_wmask(k_wmask), .w_id(k_id),
            .w_rvalid(k_rvalid), .w_rid(k_rid), .w_rdata(k_rdata),
            .d_req(x_req), .d_ready(x_rdy), .d_we(x_we), .d_nc(x_nc), .d_addr(x_addr),
            .d_wdata(x_wdata), .d_wmask(x_wmask), .d_id(x_id),
            .d_rvalid(x_rvalid), .d_rid(x_rid), .d_rdata(x_rdata)
        );
    end else begin : wcb
        assign x_req = k_req;
        assign k_rdy = x_rdy;
        assign x_we = k_we;
        assign x_nc = k_nc;
        assign x_addr = k_addr;
        assign x_wdata = k_wdata;
        assign x_wmask = k_wmask;
        assign x_id = k_id;
        assign k_rvalid = x_rvalid;
        assign k_rid = x_rid;
        assign k_rdata = x_rdata;
    end endgenerate

    // ------------------------------------------------ the memory
    reg [511:0] mem [0:ML-1];
    reg         p_v [0:63];
    integer     p_t [0:63];
    reg [511:0] p_d [0:63];
    integer now = 0, i, pick, taken = 0, refused = 0, oqmax = 0, left = 0;
    reg          h_v = 0;
    reg  [568:0] h_was;
    wire [568:0] h_is = {m_we, m_nc, m_addr, m_wdata, m_wmask, m_id};
    reg bad = 0;
    initial for (i = 0; i < 64; i = i + 1) p_v[i] = 0;
    initial for (i = 0; i < ML; i = i + 1) mem[i] = 512'd0;
    always @(posedge clk) begin
        now = now + 1;
        if (h_v && !(m_req && h_is === h_was)) begin
            if (!bad) $display("a refused request changed at cycle %0d", now);
            bad = 1;
        end
        h_v <= m_req && !m_ready && !rst;
        h_was <= h_is;
        if (m_req && !m_ready && !rst) refused = refused + 1;
        if (m_req && m_ready && !rst) begin
            taken = taken + 1;
            if (m_we) begin
                for (i = 0; i < 16; i = i + 1)
                    if (m_wmask[i]) mem[m_addr[17:6]][i * 32 +: 32] = m_wdata[i * 32 +: 32];
            end else begin
                if (p_v[m_id]) begin
                    if (!bad) $display("id %0d asked twice", m_id);
                    bad = 1;
                end
                p_v[m_id] = 1;
                p_d[m_id] = mem[m_addr[17:6]];
                p_t[m_id] = now + 1 + rnd(100);
            end
        end
        // one line that is due, starting the search anywhere
        m_rvalid <= 0;
        pick = rnd(64);
        for (i = 0; i < 64; i = i + 1)
            if (p_v[(pick + i) % 64] && p_t[(pick + i) % 64] <= now) begin
                m_rvalid <= 1;
                m_rid <= (pick + i) % 64;
                m_rdata <= p_d[(pick + i) % 64];
                p_v[(pick + i) % 64] = 0;
                i = 64;
            end
        // take or refuse, in stretches
        if (left == 0) begin
            m_ready <= rnd(4) >= `REFUSE;
            left = rnd(16) == 0 ? rnd(400) : rnd(8);
        end else left = left - 1;
        if (wk.oq_n > oqmax) oqmax = wk.oq_n;
    end

    // ------------------------------------------------ the store it must behave as
    reg         have [0:KEYS-1];
    reg [31:0]  value [0:KEYS-1];
    reg [31:0]  want [0:N-1];
    reg [1:0]   typ;
    reg [31:0]  val;
    integer     key;
    reg [31:0]  kword;                     // the key itself
    task draw(input integer q);            // the next operation, and its result
        begin
            key = rnd(KEYS);
            kword = 32'h1000 + key * 77;
            i_typ = rnd(8);
            typ = i_typ < 3 ? 2'd0 : i_typ < 6 ? 2'd1 : 2'd2;
            val = $random(seed);
            want[q] = have[key] ? value[key] : 32'd0;
            if (typ == 2'd1) begin have[key] = 1; value[key] = val; end
            if (typ == 2'd2) have[key] = 0;
        end
    endtask
    integer i_typ;

    // the core's side; inputs change after the clock edge
    task wr(input [7:0] a, input [31:0] d);
        begin
            c_en = 1; c_we = 1; c_addr = a; c_wdata = d;
            @(posedge clk); #1; c_en = 0; c_we = 0;
        end
    endtask
    reg [31:0] got;
    task rd(input [7:0] a);
        begin
            c_en = 1; c_we = 0; c_addr = a;
            @(posedge clk); #1; c_en = 0;
            while (c_wait) begin @(posedge clk); #1; end
            got = c_rdata;
            @(posedge clk); #1;
        end
    endtask
    integer last = 0;                      // when the last result came
    task check(input integer r, input integer q, input [31:0] have_it);
        begin
        last = now;
        if (have_it !== want[q]) begin
            if (!bad) $display("round %0d, operation %0d: %08x, want %08x", r, q, have_it, want[q]);
            bad = 1;
        end
        end
    endtask

    integer r, q, n, sent, back, seen, base, tag, w;
    reg [N-1:0] hit;
    initial begin
        for (q = 0; q < KEYS; q = q + 1) have[q] = 0;
        repeat (20) @(posedge clk);
        #1 rst = 0;
        repeat (20) @(posedge clk);
        #1;
        wr(8'h00, 32'h80000000);
        wr(8'h04, NODES);
        wr(8'h08, 5 | (0 << 8) | (1 << 12) | (2 << 16));
        wr(8'h0C, `BUCKETS - 1);
        wr(8'h1C, 0);
        wr(8'h2C, KEYS);
        base = 0;
        for (r = 0; r < `ROUNDS && !bad; r = r + 1) begin
            n = 1 + rnd(N);
            if (r % 2 == 0) begin
                // through the registers, up to 16 at once
                sent = 0; back = 0; hit = 0;
                while (back < n && !bad) begin
                    if (sent < n && sent - back < 16 && rnd(8) != 0) begin
                        draw(sent);
                        wr(8'h10, kword);
                        wr(8'h18, val);
                        wr(8'h14, typ);
                        sent = sent + 1;
                    end else if (back < sent) begin
                        rd(8'h20);
                        tag = got - base;
                        rd(8'h24);
                        if (tag < 0 || tag >= sent || hit[tag]) begin
                            $display("round %0d: result with tag %0d", r, tag);
                            bad = 1;
                        end else begin
                            hit[tag] = 1;
                            check(r, tag, got);
                        end
                        back = back + 1;
                    end
                end
                base = base + n;
            end else begin
                // a batch: the list straight into memory; old results made invalid
                for (q = 0; q < n; q = q + 1) begin
                    draw(q);
                    w = (LIST >> 2) + 4 * q;
                    mem[w[15:4]][w[3:0] * 32 +: 128] = {32'd0, val, kword, 30'd0, typ};
                    w = (RESL >> 2) + q;
                    mem[w[15:4]][w[3:0] * 32 +: 32] = ~want[q];
                end
                wr(8'h30, LIST);
                wr(8'h34, RESL);
                wr(8'h38, n);
                seen = 0;
                while (seen < n && !bad) begin
                    rd(8'h3C);
                    if (got > n) begin $display("round %0d: %0d of %0d done", r, got, n); bad = 1; end
                    for (q = seen; q < got && !bad; q = q + 1) begin
                        w = (RESL >> 2) + q;
                        check(r, q, mem[w[15:4]][w[3:0] * 32 +: 32]);
                    end
                    seen = got;
                end
                base = 0;                  // a batch starts the tags at 0 again
            end
        end
        $display("requests %0d, refused cycles %0d, cycles %0d, most waiting in the walker %0d",
                 taken, refused, now, oqmax);
        $display("%s", bad ? "FAIL" : "PASS");
        $finish;
    end
    // stop at the first fault; after a lost request the walker waits for ever, and
    // after a stale line it may walk a chain in circles
    always @(posedge clk) if (bad) begin
        $display("FAIL");
        $finish;
    end
    initial begin
        wait (now - last > 100000);
        $display("no result for 100000 cycles");
        $display("FAIL");
        $finish;
    end
endmodule
