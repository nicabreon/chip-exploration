// SPDX-License-Identifier: Apache-2.0
// Memory-side walker for chained hash tables (system S1 of
// docs/structured-memory.md): it sits by the DRAM controller and does the GETs
// that the core would otherwise walk itself, up to C of them at once.
//
// The shape of the table is set once (decide once): the address of the
// bucket array, of node 0, log2 of a node's size, and the word offsets of
// key, value and next inside a node (a node lies within one 64-byte line).
// A bucket holds the first node + 1, a next field the following node + 1,
// 0 ends a chain. Then for each GET the core writes the key and the bucket
// number, and later reads the value; it runs no instruction of the walk.
//
// Memory-mapped registers (byte offset in the walker's page):
//   0x00 W  bucket array address        0x10 W  key of the next GET
//   0x04 W  node 0 address              0x14 W  bucket number: starts the GET
//   0x08 W  shape: [4:0] log2 node size, [11:8] key word, [15:12] value
//           word, [19:16] next word
//   0x20 R  tag of the oldest result (GETs are tagged 0, 1, 2 ... in the
//           order they start)
//   0x24 R  value of the oldest result, and remove it (0 if the key was not
//           found)
//   0x28 R  nodes compared so far
// A read of 0x20 or 0x24 with no result waits (mm_wait) until there is one:
// the core's clock stops meanwhile. The core keeps at most QD GETs
// outstanding (written and not yet removed), so no queue overflows.
//
// With SUM = 1 (the board; 0 elsewhere) bit 20 of the shape selects row sums
// instead of walks, for embedding tables: a "GET" is then a row number r in
// 0x14 (the key is ignored) and its value the sum of the 16 words of the
// 64-byte row at node 0 + 64 r. The row is read as four requests, d_sub 0 to 3,
// and each answer must carry only the 16-byte part asked for, the rest of
// d_rdata being 0; so this mode needs a narrow DRAM port. The shape may change
// only while no GET is outstanding.
//
// DRAM side: one line read per request (d_req for a cycle), ids {1, context};
// data come back with their id (d_rvalid, d_rid), at most one line a cycle.
// d_sub tells which 16-byte part of the line holds the word asked for, so a
// DRAM port narrower than a line can read just that part (a node's fields lie
// in its first 16 bytes when nodes are 32-byte aligned).
module walker #(
    parameter C = 8,               // GETs walked at once
    parameter CW = 3,              // log2(C), at most 4
    parameter QD = 16,             // request and result queue depth
    parameter QW = 4,              // log2(QD)
    parameter SUM = 0              // 1: can also sum rows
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
    output reg  [31:0]  d_addr,
    output reg  [4:0]   d_id,
    output reg  [1:0]   d_sub,     // 16-byte part of the line that holds the word (for narrow DRAM ports)
    input  wire         d_rvalid,
    input  wire [4:0]   d_rid,
    input  wire [511:0] d_rdata
);
    // ------------------------------------------------ configuration
    reg [31:0] cfg_bucket, cfg_node;
    reg [4:0]  cfg_shift;
    reg [3:0]  key_w, val_w, next_w;
    reg [31:0] next_key;
    reg        cfg_sum;
    wire       sum = SUM != 0 && cfg_sum;

    // ------------------------------------------------ queues
    reg [31:0]  rq_key [0:QD-1];
    reg [31:0]  rq_b   [0:QD-1];
    reg [31:0]  rq_tag [0:QD-1];
    reg [QW:0]  rq_h, rq_t;
    wire        rq_empty = rq_h == rq_t;
    reg [31:0]  rs_val [0:QD-1];
    reg [31:0]  rs_tag [0:QD-1];
    reg [QW:0]  rs_h, rs_t;
    wire        rs_empty = rs_h == rs_t;
    reg [31:0]  seq, probes;

    // ------------------------------------------------ contexts
    reg [C-1:0] cv, cnode;         // busy; waiting for a node (else a bucket)
    reg [31:0]  ckey [0:C-1];
    reg [31:0]  caddr [0:C-1];
    reg [31:0]  ctag [0:C-1];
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

    // ------------------------------------------------ a line arrives
    wire          r_mine = d_rvalid & d_rid[4];
    wire [CW-1:0] rc = d_rid[CW-1:0];
    wire [31:0]   ra = caddr[rc];
    wire [3:0]    rw = ra[5:2];
    wire [31:0]   w_at = d_rdata[rw * 32 +: 32];                  // bucket head
    wire [31:0]   w_key = d_rdata[(rw + key_w) * 32 +: 32];
    wire [31:0]   w_val = d_rdata[(rw + val_w) * 32 +: 32];
    wire [31:0]   w_next = d_rdata[(rw + next_w) * 32 +: 32];
    wire          r_node = cnode[rc];
    wire          r_match = r_node && w_key == ckey[rc];
    wire [31:0]   r_link = r_node ? w_next : w_at;                // node + 1, or 0
    wire          r_done = r_mine && (r_match || r_link == 32'd0);
    wire          r_follow = r_mine && !r_done;
    wire [31:0]   r_naddr = cfg_node + ((r_link - 32'd1) << cfg_shift);

    // row sums: parts of a row arrive in any order
    reg [31:0]    cacc [0:C-1];
    reg [1:0]     cparts [0:C-1];  // parts that have arrived
    wire [127:0]  r_part = d_rdata[127:0] | d_rdata[255:128] | d_rdata[383:256] | d_rdata[511:384];
    wire [31:0]   r_acc = (cparts[rc] == 2'd0 ? 32'd0 : cacc[rc])
                        + ((r_part[31:0] + r_part[63:32]) + (r_part[95:64] + r_part[127:96]));
    reg           more;            // parts 1 to 3 of a row are being asked for
    reg [1:0]     m_sub;
    always @(posedge clk) if (sum && r_mine) cacc[rc] <= r_acc;

    // a new GET starts when no line arrived this cycle (one DRAM request a cycle);
    // a row when the one before has been asked for
    wire          start = c_free_any && !rq_empty && (sum ? !more : !r_mine);
    wire [QW-1:0] rq_hi = rq_h[QW-1:0];
    wire [31:0]   s_addr = sum ? cfg_node + (rq_b[rq_hi] << 6) : cfg_bucket + (rq_b[rq_hi] << 2);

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
        default: mm_rdata = 32'd0;
        endcase
    end

    wire [QW-1:0] rs_ti = rs_t[QW-1:0];
    wire [QW-1:0] rq_ti = rq_t[QW-1:0];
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
            more <= 1'b0;
            cfg_sum <= 1'b0;
        end else begin
            d_req <= 1'b0;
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
                    cfg_sum <= mm_wdata[20];
                end
                8'h10: next_key <= mm_wdata;
                8'h14: begin
                    rq_key[rq_ti] <= next_key;
                    rq_b[rq_ti] <= mm_wdata;
                    rq_tag[rq_ti] <= seq;
                    seq <= seq + 32'd1;
                    rq_t <= rq_t + 1'b1;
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
            // a line for a context
            if (r_mine && sum) begin
                cparts[rc] <= cparts[rc] + 2'd1;
                if (cparts[rc] == 2'd3) begin
                    cv[rc] <= 1'b0;
                    rs_val[rs_ti] <= r_acc;
                    rs_tag[rs_ti] <= ctag[rc];
                    rs_t <= rs_t + 1'b1;
                end
            end else if (r_mine) begin
                if (r_node) probes <= probes + 32'd1;
                if (r_done) begin
                    cv[rc] <= 1'b0;
                    rs_val[rs_ti] <= r_match ? w_val : 32'd0;
                    rs_tag[rs_ti] <= ctag[rc];
                    rs_t <= rs_t + 1'b1;
                end else begin
                    cnode[rc] <= 1'b1;
                    caddr[rc] <= r_naddr;
                    d_req <= 1'b1;
                    d_addr <= {r_naddr[31:6], 6'd0};
                    d_sub <= r_naddr[5:4];
                    d_id <= 5'd16 + rc;
                end
            end
            // a new GET
            if (start) begin
                cv[c_free] <= 1'b1;
                cnode[c_free] <= 1'b0;
                ckey[c_free] <= rq_key[rq_hi];
                ctag[c_free] <= rq_tag[rq_hi];
                caddr[c_free] <= s_addr;
                rq_h <= rq_h + 1'b1;
                d_req <= 1'b1;
                d_addr <= {s_addr[31:6], 6'd0};
                d_sub <= s_addr[5:4];
                d_id <= 5'd16 + c_free;
                cparts[c_free] <= 2'd0;
                more <= sum;
                m_sub <= 2'd1;
            end
            // the rest of a row: same address and id
            if (more) begin
                d_req <= 1'b1;
                d_sub <= m_sub;
                m_sub <= m_sub + 2'd1;
                more <= m_sub != 2'd3;
            end
        end
    end

    // the core must keep its GETs within the queues
`ifndef SYNTHESIS
    always @(posedge clk) if (!rst && mm_en && mm_we && mm_addr == 8'h14 &&
                              rq_t - rq_h == QD) begin
        $display("walker: request queue overflow");
        $finish;
    end
`endif
endmodule
