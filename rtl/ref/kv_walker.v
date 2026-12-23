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
//   0x2C R  PUTs refused since 0x1C was written: no node was left, the result
//           is 0 and the table unchanged
//   0x1C R  freed nodes forgotten since then: the stack was full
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
// There are two sets of these registers, 0x30..0x3C and 0x40..0x4C, one for each
// of two cores: a batch given while another runs waits, and starts when the
// other's last result is counted. So whole batches are done one after another,
// in the order given; a set takes its next batch once its last one is done.
//
// The hash takes three cycles, one shift-add step each (in one cycle it was the
// slowest path found first, tools/kv-timing.sh); a new operation waits one
// more in a register before it, so it reaches the queue 3 cycles later than
// with a hash in one cycle.
//
// DRAM side: ids are 2^IW + slot (slot < C: a context; C to C + NL - 1: a
// reader of the operation list), IW + 1 bits; writes carry no id. Requests wait in
// a queue (OQ) and leave one a cycle, in order; the first of a cycle leaves
// at once when the queue is empty and it is a read. A write's data come from
// the queue only, so that they are not made from a line that arrives in the
// same cycle (the slowest path before).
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
// d_beat: which 16 bytes of the line hold the bucket or node asked for, for a
// memory that reads or writes 16 bytes at a time (rtl/board/kv_litedram.v).
//
// Every queue is a memory with one write and one read port (up to five requests
// of one cycle are one row of the DRAM queue), so it fits an FPGA's LUT RAM.
module kv_walker #(
    parameter C = 8,               // operations walked at once
    parameter CW = 3,              // log2(C)
    parameter QD = 16,             // request and result queue depth
    parameter QW = 4,              // log2(QD)
    parameter IW = 5,              // log2 of the slots (C + NL <= 2^IW)
    parameter NL = 4,              // lines of the operation list in flight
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
    output reg  [IW:0]  d_id,
    output reg  [1:0]   d_beat,
    input  wire         d_posted,
    input  wire         d_rvalid,
    input  wire [IW:0]  d_rid,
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
    reg [31:0]  refused, forgotten;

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
    reg [31:0]  done [0:1];                   // of each set of registers
    reg [31:0]  s_list [0:1];
    reg [31:0]  s_res [0:1];
    reg [31:0]  s_n [0:1];
    reg [1:0]   s_wait;                       // batches given, not started
    reg         b_set;                        // whose batch runs, or ran last
    reg         b_busy;                       // until its last result is counted
    wire        g_wr = mm_en && mm_we && (mm_addr == 8'h38 || mm_addr == 8'h48);
    wire        g_set = mm_addr[6];
    wire        g_go = !b_busy && (s_wait != 0 || (g_wr && mm_wdata != 0));
    wire        g_who = s_wait == 0 ? g_set : s_wait[!b_set] ? !b_set : b_set;

    // ------------------------------------------------ a line arrives
    wire          r_any = d_rvalid & d_rid[IW];
    wire [IW-1:0] rslot = d_rid[IW-1:0];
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
    wire          fs_any = fs_n != 0;
    wire          a_full = !fs_any && next_new >= cfg_limit;      // no node left
    wire          r_ins = r_done && r_end && r_typ == PUT && !a_full;     // insert a node
    wire          r_upd = r_done && r_match && r_typ == PUT;      // change a value
    wire          r_del = r_done && r_match && r_typ == DEL;      // unlink a node
    wire [31:0]   r_res = r_match ? w_val : 32'd0;
    // the node an insert takes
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
        8'h2C: mm_rdata = refused;
        8'h1C: mm_rdata = forgotten;
        8'h3C: mm_rdata = done[0];
        8'h4C: mm_rdata = done[1];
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

    // ------------------------------------------------ requests waiting for DRAM
    reg [OQW:0]   oq_h, oq_t;                        // rows
    reg [OQW:0]   oq_n;                              // requests in them
    wire          oq_room = oq_n <= OQ - 5;          // room for all of a cycle's requests
    wire          start = c_free_any && !rq_empty && !s_clash && oq_room;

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

    // ------------------------------------------------ the request queue to DRAM
    // the requests of this cycle, in order: a context's read of the next node,
    // its write of a word or its new node; the bucket of that new node; a new
    // operation's bucket; a line of the list; a line of results
    wire [4:0]    n_v = {f_go && oq_room, b_ask && oq_room, start, r_ins,
                         r_follow || r_upd || r_del || r_ins};
    wire [31:0]   n_a0 = r_follow ? r_naddr : r_upd ? ra + (val_w << 2) : r_del ? cprev[rc] : a_addr;
    wire [31:0]   n_d0 = r_upd ? cval[rc] : r_del ? w_next : ckey[rc];
    wire [2:0]    n_n = n_v[0] + n_v[1] + n_v[2] + n_v[3] + n_v[4];
    localparam    RWD = 32 + 32 + 32 + 32 + 2 + IW +      // address, key or word, value, head; write, insert; id
                        32 + 32 +                        // address, node + 1
                        32 + IW + 32 + IW +              // two reads: address, id
                        32 + 16 + 512;                   // address, mask, results
    wire [RWD-1:0] n_row = {n_a0, n_d0, cval[rc], r_head, !r_follow, r_ins, rslot,
                            cbaddr[rc], a_node + 32'd1,
                            s_addr, {{(IW-CW){1'b0}}, c_free},
                            b_list + (b_rq_line << 6), b_lid,
                            b_res + (f_line << 6), f_want, lb_data[f_i]};
    wire [IW-1:0] b_lid = C + b_rs;
    // a row of the queue: these, and which of them are requests still to send
    reg [RWD-1:0] oq_row [0:OQ-1];
    reg [4:0]     oq_v [0:OQ-1];
    reg [4:0]     o_sent;                            // of the oldest row
    wire          oq_any = oq_h != oq_t;
    wire [4:0]    h_v = oq_v[oq_h[OQW-1:0]] & ~o_sent;
    wire          n_rd = n_v[0] ? r_follow : n_v[2] || n_v[3];       // its first is a read
    wire [4:0]    o_v = oq_any ? h_v : n_rd ? n_v : 5'd0;
    wire [4:0]    o_pick = o_v & (~o_v + 5'd1);      // the first of them
    wire          o_go = !(d_req && !d_ready) && o_v != 0;
    wire [4:0]    n_keep = n_v & ~(!oq_any && o_go ? o_pick : 5'd0);
    wire          o_pop = oq_any && o_go && h_v == o_pick;
    // the request it stands for
    wire [31:0]   q_a0, x_d0, x_val, x_head, x_a1, x_d1, q_a2, q_a3, x_a4;
    wire          q_we, x_ins;
    wire [IW-1:0] q_id0, q_id2, q_id3;
    wire [15:0]   x_mask;
    wire [511:0]  x_res;
    assign {q_a0, x_d0, x_val, x_head, q_we, x_ins, q_id0, x_a1, x_d1, q_a2, q_id2, q_a3, q_id3,
            x_a4, x_mask, x_res} = oq_row[oq_h[OQW-1:0]];
    // the reads may be of this cycle
    wire [31:0]   x_a0 = oq_any ? q_a0 : r_naddr;
    wire [31:0]   x_a2 = oq_any ? q_a2 : s_addr;
    wire [31:0]   x_a3 = oq_any ? q_a3 : b_list + (b_rq_line << 6);
    wire          x_we = oq_any && q_we;
    wire [IW-1:0] x_id0 = oq_any ? q_id0 : rslot;
    wire [IW-1:0] x_id2 = oq_any ? q_id2 : {{(IW-CW){1'b0}}, c_free};
    wire [IW-1:0] x_id3 = oq_any ? q_id3 : b_lid;
    wire [31:0]   x_addr = (x_a0 & {32{o_pick[0]}}) | (x_a1 & {32{o_pick[1]}}) | (x_a2 & {32{o_pick[2]}}) |
                           (x_a3 & {32{o_pick[3]}}) | (x_a4 & {32{o_pick[4]}});
    wire [IW:0]   x_id = o_pick[0] && !x_we ? {1'b1, x_id0} : o_pick[2] ? {1'b1, x_id2} :
                         o_pick[3] ? {1'b1, x_id3} : {(IW+1){1'b0}};
    reg [511:0]   x_wd;                              // its data and mask
    reg [15:0]    x_wm;
    always @(*) begin
        x_wd = 512'd0;
        x_wm = 16'd0;
        if (o_pick[4]) begin
            x_wd = x_res;
            x_wm = x_mask;
        end else if (o_pick[1]) begin
            x_wd[x_a1[5:2] * 32 +: 32] = x_d1;
            x_wm = 16'd1 << x_a1[5:2];
        end else if (o_pick[0] && x_ins) begin
            x_wd[(q_a0[5:2] + key_w) * 32 +: 32] = x_d0;
            x_wd[(q_a0[5:2] + val_w) * 32 +: 32] = x_val;
            x_wd[(q_a0[5:2] + next_w) * 32 +: 32] = x_head;
            x_wm = (16'd1 << (q_a0[5:2] + key_w)) | (16'd1 << (q_a0[5:2] + val_w)) |
                   (16'd1 << (q_a0[5:2] + next_w));
        end else if (o_pick[0] && x_we) begin
            x_wd[q_a0[5:2] * 32 +: 32] = x_d0;
            x_wm = 16'd1 << q_a0[5:2];
        end
    end
    always @(posedge clk) if (n_keep != 0) begin
        oq_row[oq_t[OQW-1:0]] <= n_row;
        oq_v[oq_t[OQW-1:0]] <= n_keep;
    end

    integer i;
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
            refused <= 32'd0;
            forgotten <= 32'd0;
            cfg_limit <= 32'd0;
            b_on <= 1'b0;
            l_busy <= {NL{1'b0}};
            l_rdy <= {NL{1'b0}};
            done[0] <= 32'd0;
            done[1] <= 32'd0;
            s_wait <= 2'd0;
            b_set <= 1'b0;
            b_busy <= 1'b0;
            oq_h <= 0;
            oq_t <= 0;
            oq_n <= 0;
            o_sent <= 5'd0;
            h0_v <= 1'b0;
            h1_v <= 1'b0;
            h2_v <= 1'b0;
            for (i = 0; i < LB; i = i + 1) lb_mask[i] <= 16'd0;
        end else begin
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
                    refused <= 32'd0;
                    forgotten <= 32'd0;
                end
                8'h2C: cfg_limit <= mm_wdata;
                8'h30, 8'h40: s_list[g_set] <= mm_wdata;
                8'h34, 8'h44: s_res[g_set] <= mm_wdata;
                8'h38, 8'h48: begin
                    s_n[g_set] <= mm_wdata;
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
                end
                if (r_del) begin
                    if (fs_n == FS) forgotten <= forgotten + 32'd1;
                    else begin
                        fs[fs_n] <= r_nnum;
                        fs_n <= fs_n + 1'b1;
                    end
                end
                if (r_ins) begin
                    if (fs_any) fs_n <= fs_n - 1'b1;
                    else next_new <= next_new + 32'd1;
                end
                if (r_end && r_typ == PUT && a_full) refused <= refused + 32'd1;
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
            if (start) begin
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
            end
            // batches: ask for a line of the list, push an operation, write a
            // line of results
            if (b_ask && oq_room) begin
                l_busy[b_rs] <= 1'b1;
                b_rq_line <= b_rq_line + 32'd1;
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
                lb_mask[f_i] <= 16'd0;
                f_line <= f_line + 32'd1;
                if ((f_line + 1) * 16 >= b_n) b_on <= 1'b0;
            end
            // a line of results is at the controller: 16 of them, or the rest
            // batches: the next one starts, the results of this one are counted
            if (g_wr) begin
                done[g_set] <= 32'd0;
                s_wait[g_set] <= mm_wdata != 0;
            end
            if (g_go) begin
                s_wait[g_who] <= 1'b0;
                b_set <= g_who;
                b_busy <= 1'b1;
                b_on <= 1'b1;
                b_list <= s_list[g_who];
                b_res <= s_res[g_who];
                b_n <= s_wait == 0 ? mm_wdata : s_n[g_who];
                b_rq_line <= 32'd0;
                b_push_line <= 32'd0;
                b_sub <= 2'd0;
                f_line <= 32'd0;
            end
            if (d_posted) begin
                done[b_set] <= b_n - done[b_set] >= 16 ? done[b_set] + 32'd16 : b_n;
                if (b_n - done[b_set] <= 16) b_busy <= 1'b0;
            end

            // send one request if the last one was taken, queue the rest
            if (n_keep != 0) oq_t <= oq_t + 1'b1;
            oq_n <= oq_n + n_n - o_go;
            if (oq_any && o_go) begin
                o_sent <= o_pop ? 5'd0 : o_sent | o_pick;
                if (o_pop) oq_h <= oq_h + 1'b1;
            end
            if (d_req && !d_ready) begin
                // refused: it stays, and all of this cycle's wait
            end else begin
                d_req <= o_v != 0;
                if (o_v != 0) begin
                    d_we <= o_pick[4] | o_pick[1] | (o_pick[0] & x_we);
                    d_nc <= o_pick[4] | o_pick[3];
                    d_addr <= {x_addr[31:6], 6'd0};
                    d_beat <= x_addr[5:4];
                    d_wdata <= x_wd;
                    d_wmask <= x_wm;
                    d_id <= x_id;
                end
            end
        end
    end

`ifndef SYNTHESIS
    initial if (OQ < 3 * C + NL + LB) begin
        $display("kv_walker: OQ must be at least %0d", 3 * C + NL + LB);
        $finish;
    end
    initial if (C + NL > (1 << IW) || C > (1 << CW)) begin
        $display("kv_walker: IW or CW is too small");
        $finish;
    end
    always @(posedge clk) if (!rst && oq_n + n_n > OQ) begin
        $display("kv_walker: request queue overflow");
        $finish;
    end
    always @(posedge clk) if (!rst && mm_en && mm_we && mm_addr == 8'h14 && rq_full) begin
        $display("kv_walker: request queue overflow (core)");
        $finish;
    end
`endif
endmodule
