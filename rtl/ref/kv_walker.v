// SPDX-License-Identifier: Apache-2.0
// A walker that owns its hash table (system S2 of docs/structured-memory.md,
// step 9). The walker of S1 (rtl/ref/walker.v) only reads a table that the
// core builds and changes; the core must hand the table over after every
// change. Here the core never touches the table: it gives a key (and a
// value) and an operation, GET, PUT or DELETE, and the walker hashes the key,
// walks the chain, and reads and writes DRAM itself. The core sees no
// address of the table, so it needs neither pointers into it nor a
// translation of them (on Linux: no huge page, no physical address in user
// space; only this register page and, for batches, two lists are mapped).
//
// The table is the one of S1 and bench/hashget.c: an array of buckets, each
// holding its first node + 1 (0: empty), and nodes of 2^shift bytes within a
// 64-byte line, with key, value and next (the following node + 1, or 0).
// - GET k: the value of k, or 0.
// - PUT k v: if k is there, its value becomes v and the old one is the
//   result; otherwise a node is taken (key k, value v, next the old head)
//   and put at the head of the chain, and the result is 0.
// - DELETE k: k's node is unlinked and its number kept for reuse; the
//   result is its value, or 0.
// Nodes are taken from a stack of freed ones (FS deep, on chip), else from
// the next never-used one. Writes change single words (a DRAM write with a
// data mask), so two nodes in one line do not get in each other's way.
//
// Order: operations start in the order they are given, up to C at once. One
// that writes (PUT, DELETE) does not start while another on the same bucket
// is under way, nor does any operation while a write on its bucket is: so
// every bucket sees its operations in order, and the results are those of
// doing them one after another. GETs on one bucket may overlap.
//
// Memory-mapped registers (byte offset in the walker's page):
//   0x00 W  bucket array address        0x10 W  key of the next operation
//   0x04 W  node 0 address              0x18 W  value of the next operation
//   0x08 W  shape: [4:0] log2 node size, 0x14 W  operation, 0 GET, 1 PUT,
//           [11:8] key word, [15:12]            2 DELETE: starts it
//           value word, [19:16] next     0x1C W  first never-used node; also
//           word                                 empties the stack of freed
//   0x0C W  buckets - 1 (a power of 2            nodes
//           minus 1)                     0x2C W  nodes in all
//   0x20 R  tag of the oldest result (operations are tagged 0, 1, 2 ... in
//           the order they start)
//   0x24 R  value of the oldest result, and remove it
//   0x28 R  nodes compared so far
// A read of 0x20 or 0x24 with no result waits (mm_wait), as in S1. The core
// keeps at most QD operations outstanding.
//
// Batches (one command for n operations): the core writes the list address
// to 0x30, the result list address to 0x34 and n to 0x38, which starts it;
// no other operation may be outstanding then. Operation i is the 16 bytes at
// list + 16 i: type, key, value, unused. The walker reads the list a line at
// a time (NL lines in flight), and writes result i to the word at results +
// 4 i, a line at a time, in order. 0x3C (R) counts the results written, all
// with a lower index included: those whose line the DRAM controller has taken
// (d_posted), so the core finds them there. Neither list is cached by the
// walker's cache.
//
// The hash takes three cycles, one shift-add step each (in one cycle it was the
// slowest path found first, tools/kv-timing.sh); a new operation waits one
// more in a register before it, so it reaches the queue 3 cycles later than
// with a hash in one cycle.
//
// DRAM side: ids are 32 + slot (slot < C: a context; C to C + NL - 1: a
// reader of the operation list), 6 bits; writes carry no id. Requests wait in
// a queue (OQ) and leave one a cycle, in order; the first of a cycle leaves
// at once when the queue is empty.
// The controller may refuse: a request is taken in a cycle with d_req and
// d_ready, and stays unchanged on the outputs until then. Lines read must
// always be taken by the walker (there is no wait the other way). While
// requests wait, the queue cannot overflow: behind a context's read nothing
// more of it can follow until that read has left, so each context has at most
// two writes and one read there, and the lists add NL reads and about LB
// writes. OQ must be at least 3 C + NL + LB.
// d_posted: one pulse for each write with d_nc that the controller (not a
// cache or a clock crossing on the way) has taken.
//
// Behavioural in places, for simulation: the queues and stacks are register
// files with several write ports; a full table or stack ends the simulation.
module kv_walker #(
    parameter C = 8,               // operations walked at once
    parameter CW = 3,              // log2(C)
    parameter QD = 16,             // request and result queue depth
    parameter QW = 4,              // log2(QD)
    parameter NL = 4,              // lines of the operation list in flight (C + NL <= 32)
    parameter FS = 256,            // freed nodes kept for reuse
    parameter FSW = 8,             // log2(FS)
    parameter LB = 8,              // result lines being gathered
    parameter LBW = 3,             // log2(LB)
    parameter OQ = 64,             // DRAM requests waiting (>= 3 C + NL + LB)
    parameter OQW = 6              // log2(OQ)
) (
    input  wire         clk,
    input  wire         rst,
    // memory-mapped registers
    input  wire         mm_en,
    input  wire         mm_we,
    input  wire [7:0]   mm_addr,
    input  wire [31:0]  mm_wdata,
    output reg  [31:0]  mm_rdata,
    output wire         mm_wait,
    // DRAM
    output reg          d_req,
    input  wire         d_ready,
    output reg          d_we,
    output reg          d_nc,      // not to be cached (the batch lists)
    output reg  [31:0]  d_addr,
    output reg  [511:0] d_wdata,
    output reg  [15:0]  d_wmask,
    output reg  [5:0]   d_id,
    input  wire         d_posted,
    input  wire         d_rvalid,
    input  wire [5:0]   d_rid,
    input  wire [511:0] d_rdata
);
    localparam GET = 2'd0, PUT = 2'd1, DEL = 2'd2;

    // the key's bucket: the shift-add hash of bench/hashget.c, in three steps
    function [31:0] hb1(input [31:0] x);
        reg [31:0] y;
        begin
            y = x + (x << 10);
            hb1 = y ^ (y >> 6);
        end
    endfunction
    function [31:0] hb2(input [31:0] x);
        reg [31:0] y;
        begin
            y = x + (x << 3);
            hb2 = y ^ (y >> 11);
        end
    endfunction
    function [31:0] hb3(input [31:0] x);
        hb3 = x + (x << 15);
    endfunction

    // ------------------------------------------------ configuration
    reg [31:0] cfg_bucket, cfg_node, cfg_mask, cfg_limit;
    reg [4:0]  cfg_shift;
    reg [3:0]  key_w, val_w, next_w;
    reg [31:0] next_key, next_val;

    // ------------------------------------------------ node allocation
    reg [31:0]  fs [0:FS-1];
    reg [FSW:0] fs_n;
    reg [31:0]  next_new;

    // ------------------------------------------------ queues
    reg [31:0]  rq_key [0:QD-1];
    reg [31:0]  rq_val [0:QD-1];
    reg [1:0]   rq_typ [0:QD-1];
    reg [31:0]  rq_b   [0:QD-1];
    reg [31:0]  rq_tag [0:QD-1];
    reg [QW:0]  rq_h, rq_t;
    wire        rq_empty = rq_h == rq_t;
    // operations being hashed, on their way to the queue: h0 as given, h1 and
    // h2 after one and two steps
    reg         h0_v, h1_v, h2_v;
    reg [31:0]  h0_x, h1_x, h2_x;      // the hash so far
    reg [31:0]  h0_key, h1_key, h2_key, h0_val, h1_val, h2_val, h0_tag, h1_tag, h2_tag;
    reg [1:0]   h0_typ, h1_typ, h2_typ;
    // (in QW + 1 bits, so it holds when they wrap)
    wire [QW:0] rq_n = rq_t - rq_h + h0_v + h1_v + h2_v;
    wire        rq_full = rq_n == QD;
    reg [31:0]  rs_val [0:QD-1];
    reg [31:0]  rs_tag [0:QD-1];
    reg [QW:0]  rs_h, rs_t;
    wire        rs_empty = rs_h == rs_t;
    reg [31:0]  seq, probes;

    // ------------------------------------------------ contexts
    reg [C-1:0] cv, cnode;         // busy; waiting for a node (else a bucket)
    reg [1:0]   ctyp  [0:C-1];
    reg [31:0]  ckey  [0:C-1];
    reg [31:0]  cval  [0:C-1];
    reg [31:0]  cbkt  [0:C-1];     // bucket number
    reg [31:0]  cbaddr [0:C-1];    // its address
    reg [31:0]  caddr [0:C-1];     // address of the bucket or node asked for
    reg [31:0]  cprev [0:C-1];     // address of the word that links to it
    reg [31:0]  chead [0:C-1];     // the bucket's first node + 1
    reg [31:0]  ctag  [0:C-1];
    reg         c_free_any;
    reg [CW-1:0] c_free;
    integer k;
    always @(*) begin
        c_free_any = 1'b0;
        c_free = {CW{1'b0}};
        for (k = C - 1; k >= 0; k = k - 1)
            if (!cv[k]) begin
                c_free_any = 1'b1;
                c_free = k;
            end
    end

    // ------------------------------------------------ batches
    reg         b_on;
    reg [31:0]  b_list, b_res, b_n;
    reg [31:0]  b_rq_line, b_push_line; // next line to ask for, to push from
    reg [1:0]   b_sub;
    reg [NL-1:0] l_busy, l_rdy;
    reg [511:0] lbuf [0:NL-1];
    reg [511:0] lb_data [0:LB-1];
    reg [15:0]  lb_mask [0:LB-1];
    reg [31:0]  f_line;            // next result line to write
    reg [31:0]  done;

    // ------------------------------------------------ a line arrives
    wire          r_any = d_rvalid & d_rid[5];
    wire [4:0]    rslot = d_rid[4:0];
    wire          r_mine = r_any && rslot < C;
    wire [CW-1:0] rc = rslot[CW-1:0];
    wire [31:0]   ra = caddr[rc];
    wire [3:0]    rw = ra[5:2];
    wire [31:0]   w_at = d_rdata[rw * 32 +: 32];                  // bucket head
    wire [31:0]   w_key = d_rdata[(rw + key_w) * 32 +: 32];
    wire [31:0]   w_val = d_rdata[(rw + val_w) * 32 +: 32];
    wire [31:0]   w_next = d_rdata[(rw + next_w) * 32 +: 32];
    wire          r_node = cnode[rc];
    wire [1:0]    r_typ = ctyp[rc];
    wire          r_match = r_node && w_key == ckey[rc];
    wire [31:0]   r_link = r_node ? w_next : w_at;                // node + 1, or 0
    wire          r_end = !r_match && r_link == 32'd0;
    wire          r_done = r_mine && (r_match || r_end);
    wire          r_follow = r_mine && !r_done;
    wire [31:0]   r_naddr = cfg_node + ((r_link - 32'd1) << cfg_shift);
    wire          r_ins = r_done && r_end && r_typ == PUT;        // insert a node
    wire          r_upd = r_done && r_match && r_typ == PUT;      // change a value
    wire          r_del = r_done && r_match && r_typ == DEL;      // unlink a node
    wire [31:0]   r_res = r_match ? w_val : 32'd0;
    // the node an insert takes
    wire          fs_any = fs_n != 0;
    wire [31:0]   a_node = fs_any ? fs[fs_n - 1'b1] : next_new;
    wire [31:0]   a_addr = cfg_node + (a_node << cfg_shift);
    wire [31:0]   r_head = r_node ? chead[rc] : w_at;
    wire [31:0]   r_nnum = (ra - cfg_node) >> cfg_shift;        // the node read

    // ------------------------------------------------ registers
    reg        rd_pend;
    reg [7:0]  rd_reg;
    wire       rd_res = rd_reg == 8'h20 || rd_reg == 8'h24;
    assign mm_wait = rd_pend && rd_res && rs_empty;
    wire       rd_take = rd_pend && !mm_wait;
    wire [QW-1:0] rs_hi = rs_h[QW-1:0];
    always @(*) begin
        case (rd_reg)
        8'h20: mm_rdata = rs_tag[rs_hi];
        8'h24: mm_rdata = rs_val[rs_hi];
        8'h28: mm_rdata = probes;
        8'h3C: mm_rdata = done;
        default: mm_rdata = 32'd0;
        endcase
    end

    // ------------------------------------------------ starting an operation
    wire [QW-1:0] rq_hi = rq_h[QW-1:0];
    wire          s_wr = rq_typ[rq_hi] != GET;
    reg           s_clash;
    always @(*) begin
        s_clash = 1'b0;
        for (k = 0; k < C; k = k + 1)
            if (cv[k] && cbkt[k] == rq_b[rq_hi] && (s_wr || ctyp[k] != GET)) s_clash = 1'b1;
    end
    wire [31:0]   s_addr = cfg_bucket + (rq_b[rq_hi] << 2);

    // ------------------------------------------------ the request queue to DRAM
    reg           oq_we [0:OQ-1], oq_nc [0:OQ-1];
    reg [31:0]    oq_addr [0:OQ-1];
    reg [511:0]   oq_wdata [0:OQ-1];
    reg [15:0]    oq_wmask [0:OQ-1];
    reg [5:0]     oq_id [0:OQ-1];
    reg [OQW:0]   oq_h, oq_t;
    wire [OQW:0]  oq_n = oq_t - oq_h;
    wire          oq_room = oq_n <= OQ - 5;          // room for all of a cycle's requests
    // requests of this cycle, in order
    reg           n_we [0:4], n_nc [0:4];
    reg [31:0]    n_addr [0:4];
    reg [511:0]   n_wdata [0:4];
    reg [15:0]    n_wmask [0:4];
    reg [5:0]     n_id [0:4];
    integer       nn;
    task req(input we, input nc, input [31:0] addr, input [511:0] wdata,
             input [15:0] wmask, input [5:0] id);
        begin
            n_we[nn] = we; n_nc[nn] = nc; n_addr[nn] = {addr[31:6], 6'd0};
            n_wdata[nn] = wdata; n_wmask[nn] = wmask; n_id[nn] = id;
            nn = nn + 1;
        end
    endtask
    // one word written
    reg [511:0] wd;
    task wr1(input [31:0] addr, input [31:0] v);
        begin
            wd = 512'd0;
            wd[addr[5:2] * 32 +: 32] = v;
            req(1'b1, 1'b0, addr, wd, 16'd1 << addr[5:2], 6'd0);
        end
    endtask

    // ------------------------------------------------ batch: what may happen now
    wire [NL-1:0] b_ps = b_push_line % NL;
    wire [31:0]   b_op = b_push_line * 4 + b_sub;                 // its index
    wire [511:0]  b_line = lbuf[b_ps];
    wire          b_push = b_on && l_rdy[b_ps] && !rq_full && b_op < b_n &&
                           (b_op >> 4) < f_line + LB &&
                           !(mm_en && mm_we && mm_addr == 8'h14);
    wire [NL-1:0] b_rs = b_rq_line % NL;
    wire          b_ask = b_on && b_rq_line * 4 < b_n && b_rq_line < b_push_line + NL &&
                          !l_busy[b_rs];
    wire [LBW-1:0] f_i = f_line % LB;
    wire [31:0]   f_left = b_n - f_line * 16;
    wire [15:0]   f_want = f_left >= 16 ? 16'hffff : (16'd1 << f_left[3:0]) - 16'd1;
    wire          f_go = b_on && f_line * 16 < b_n && lb_mask[f_i] == f_want;

    integer i, j;
    reg [31:0] t;
    always @(posedge clk) begin
        if (rst) begin
            cv <= {C{1'b0}};
            rq_h <= 0;
            rq_t <= 0;
            rs_h <= 0;
            rs_t <= 0;
            seq <= 32'd0;
            probes <= 32'd0;
            rd_pend <= 1'b0;
            d_req <= 1'b0;
            fs_n <= 0;
            next_new <= 32'd0;
            cfg_limit <= 32'd0;
            b_on <= 1'b0;
            l_busy <= {NL{1'b0}};
            l_rdy <= {NL{1'b0}};
            done <= 32'd0;
            oq_h = 0;
            oq_t = 0;
            h0_v <= 1'b0;
            h1_v <= 1'b0;
            h2_v <= 1'b0;
            for (i = 0; i < LB; i = i + 1) lb_mask[i] <= 16'd0;
        end else begin
            nn = 0;
            // the hash, a step a cycle, then the queue
            h0_v <= 1'b0;
            h1_v <= h0_v;
            h1_x <= hb1(h0_x);
            h1_key <= h0_key; h1_val <= h0_val; h1_typ <= h0_typ; h1_tag <= h0_tag;
            h2_v <= h1_v;
            h2_x <= hb2(h1_x);
            h2_key <= h1_key; h2_val <= h1_val; h2_typ <= h1_typ; h2_tag <= h1_tag;
            if (h2_v) begin
                rq_key[rq_t[QW-1:0]] <= h2_key;
                rq_val[rq_t[QW-1:0]] <= h2_val;
                rq_typ[rq_t[QW-1:0]] <= h2_typ;
                rq_b[rq_t[QW-1:0]] <= hb3(h2_x) & cfg_mask;
                rq_tag[rq_t[QW-1:0]] <= h2_tag;
                rq_t <= rq_t + 1'b1;
            end
            // registers written by the core
            if (mm_en && mm_we) begin
                case (mm_addr)
                8'h00: cfg_bucket <= mm_wdata;
                8'h04: cfg_node <= mm_wdata;
                8'h08: begin
                    cfg_shift <= mm_wdata[4:0];
                    key_w <= mm_wdata[11:8];
                    val_w <= mm_wdata[15:12];
                    next_w <= mm_wdata[19:16];
                end
                8'h0C: cfg_mask <= mm_wdata;
                8'h10: next_key <= mm_wdata;
                8'h18: next_val <= mm_wdata;
                8'h14: begin
                    h0_v <= 1'b1;
                    h0_x <= next_key;
                    h0_key <= next_key;
                    h0_val <= next_val;
                    h0_typ <= mm_wdata[1:0];
                    h0_tag <= seq;
                    seq <= seq + 32'd1;
                end
                8'h1C: begin
                    next_new <= mm_wdata;
                    fs_n <= 0;
                end
                8'h2C: cfg_limit <= mm_wdata;
                8'h30: b_list <= mm_wdata;
                8'h34: b_res <= mm_wdata;
                8'h38: begin
                    b_n <= mm_wdata;
                    b_on <= mm_wdata != 0;
                    b_rq_line <= 32'd0;
                    b_push_line <= 32'd0;
                    b_sub <= 2'd0;
                    f_line <= 32'd0;
                    seq <= 32'd0;
                end
                default: ;
                endcase
            end
            // reads by the core
            if (mm_en && !mm_we) begin
                rd_pend <= 1'b1;
                rd_reg <= mm_addr;
            end else if (rd_take)
                rd_pend <= 1'b0;
            if (rd_take && rd_reg == 8'h24) rs_h <= rs_h + 1'b1;

            // a line of the operation list
            if (r_any && !r_mine) begin
                lbuf[rslot - C] <= d_rdata;
                l_rdy[rslot - C] <= 1'b1;
            end
            // a line for a context
            if (r_mine) begin
                if (r_node) probes <= probes + 32'd1;
                if (r_follow) begin
                    cnode[rc] <= 1'b1;
                    caddr[rc] <= r_naddr;
                    cprev[rc] <= r_node ? ra + (next_w << 2) : ra;
                    if (!r_node) chead[rc] <= w_at;
                    req(1'b0, 1'b0, r_naddr, 512'd0, 16'd0, 6'd32 + rc);
                end
                if (r_upd) wr1(ra + (val_w << 2), cval[rc]);
                if (r_del) begin
                    wr1(cprev[rc], w_next);
`ifndef SYNTHESIS
                    if (fs_n == FS) begin
                        $display("kv_walker: more than %0d freed nodes", FS);
                        $finish;
                    end
`endif
                    fs[fs_n] <= r_nnum;
                    fs_n <= fs_n + 1'b1;
                end
                if (r_ins) begin
`ifndef SYNTHESIS
                    if (!fs_any && next_new >= cfg_limit) begin
                        $display("kv_walker: table full (%0d nodes)", cfg_limit);
                        $finish;
                    end
`endif
                    if (fs_any) fs_n <= fs_n - 1'b1;
                    else next_new <= next_new + 32'd1;
                    wd = 512'd0;
                    wd[(a_addr[5:2] + key_w) * 32 +: 32] = ckey[rc];
                    wd[(a_addr[5:2] + val_w) * 32 +: 32] = cval[rc];
                    wd[(a_addr[5:2] + next_w) * 32 +: 32] = r_head;
                    req(1'b1, 1'b0, a_addr, wd,
                        (16'd1 << (a_addr[5:2] + key_w)) | (16'd1 << (a_addr[5:2] + val_w)) |
                        (16'd1 << (a_addr[5:2] + next_w)), 6'd0);
                    wr1(cbaddr[rc], a_node + 32'd1);
                end
                if (r_done) begin
                    cv[rc] <= 1'b0;
                    if (b_on) begin
                        t = ctag[rc];
                        lb_data[(t >> 4) % LB][t[3:0] * 32 +: 32] <= r_res;
                        lb_mask[(t >> 4) % LB][t[3:0]] <= 1'b1;
                    end else begin
                        rs_val[rs_t[QW-1:0]] <= r_res;
                        rs_tag[rs_t[QW-1:0]] <= ctag[rc];
                        rs_t <= rs_t + 1'b1;
                    end
                end
            end
            // a new operation
            if (c_free_any && !rq_empty && !s_clash && oq_room) begin
                cv[c_free] <= 1'b1;
                cnode[c_free] <= 1'b0;
                ctyp[c_free] <= rq_typ[rq_hi];
                ckey[c_free] <= rq_key[rq_hi];
                cval[c_free] <= rq_val[rq_hi];
                cbkt[c_free] <= rq_b[rq_hi];
                cbaddr[c_free] <= s_addr;
                caddr[c_free] <= s_addr;
                ctag[c_free] <= rq_tag[rq_hi];
                rq_h <= rq_h + 1'b1;
                req(1'b0, 1'b0, s_addr, 512'd0, 16'd0, 6'd32 + c_free);
            end
            // batches: ask for a line of the list, push an operation, write a
            // line of results
            if (b_ask && oq_room) begin
                l_busy[b_rs] <= 1'b1;
                b_rq_line <= b_rq_line + 32'd1;
                req(1'b0, 1'b1, b_list + (b_rq_line << 6), 512'd0, 16'd0, 6'd32 + C + b_rs);
            end
            if (b_push) begin
                h0_v <= 1'b1;
                h0_x <= b_line[(b_sub * 4 + 1) * 32 +: 32];
                h0_key <= b_line[(b_sub * 4 + 1) * 32 +: 32];
                h0_val <= b_line[(b_sub * 4 + 2) * 32 +: 32];
                h0_typ <= b_line[(b_sub * 4) * 32 +: 2];
                h0_tag <= b_op;
                b_sub <= b_sub + 2'd1;
                if (b_sub == 2'd3 || b_op + 1 == b_n) begin
                    l_rdy[b_ps] <= 1'b0;
                    l_busy[b_ps] <= 1'b0;
                    b_push_line <= b_push_line + 32'd1;
                    b_sub <= 2'd0;
                end
            end
            if (f_go && oq_room) begin
                req(1'b1, 1'b1, b_res + (f_line << 6), lb_data[f_i], f_want, 6'd0);
                lb_mask[f_i] <= 16'd0;
                f_line <= f_line + 32'd1;
                if ((f_line + 1) * 16 >= b_n) b_on <= 1'b0;
            end
            // a line of results is at the controller: 16 of them, or the rest
            if (mm_en && mm_we && mm_addr == 8'h38) done <= 32'd0;
            else if (d_posted) done <= b_n - done >= 16 ? done + 32'd16 : b_n;

            // send one request if the last one was taken, queue the rest
`ifndef SYNTHESIS
            if (oq_n + nn > OQ) begin
                $display("kv_walker: request queue overflow");
                $finish;
            end
`endif
            j = 0;
            if (d_req && !d_ready) begin
                // refused: it stays, and all of this cycle's wait
            end else if (oq_h != oq_t) begin
                d_req <= 1'b1;
                d_we <= oq_we[oq_h[OQW-1:0]]; d_nc <= oq_nc[oq_h[OQW-1:0]];
                d_addr <= oq_addr[oq_h[OQW-1:0]]; d_wdata <= oq_wdata[oq_h[OQW-1:0]];
                d_wmask <= oq_wmask[oq_h[OQW-1:0]]; d_id <= oq_id[oq_h[OQW-1:0]];
                oq_h = oq_h + 1'b1;
            end else if (nn > 0) begin
                d_req <= 1'b1;
                d_we <= n_we[0]; d_nc <= n_nc[0]; d_addr <= n_addr[0];
                d_wdata <= n_wdata[0]; d_wmask <= n_wmask[0]; d_id <= n_id[0];
                j = 1;
            end else begin
                d_req <= 1'b0;
            end
            for (i = 0; i < 5; i = i + 1)
                if (i >= j && i < nn) begin
                    oq_we[oq_t[OQW-1:0]] = n_we[i]; oq_nc[oq_t[OQW-1:0]] = n_nc[i];
                    oq_addr[oq_t[OQW-1:0]] = n_addr[i]; oq_wdata[oq_t[OQW-1:0]] = n_wdata[i];
                    oq_wmask[oq_t[OQW-1:0]] = n_wmask[i]; oq_id[oq_t[OQW-1:0]] = n_id[i];
                    oq_t = oq_t + 1'b1;
                end
        end
    end

`ifndef SYNTHESIS
    initial if (OQ < 3 * C + NL + LB) begin
        $display("kv_walker: OQ must be at least %0d", 3 * C + NL + LB);
        $finish;
    end
    always @(posedge clk) if (!rst && mm_en && mm_we && mm_addr == 8'h14 && rq_full) begin
        $display("kv_walker: request queue overflow (core)");
        $finish;
    end
`endif
endmodule
