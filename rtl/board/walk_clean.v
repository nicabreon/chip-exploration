// SPDX-License-Identifier: Apache-2.0
// Hands a table over to the walker: writes back the lines of an address
// range that the CPU's data cache may still hold dirty. The walker reads DRAM
// directly, so it must not start before that.
//
// A line leaves the cache when somebody reads it through the CPU's coherent
// DMA port: the coherence hub probes the cache, and a dirty line goes to DRAM
// before the read is answered (the line stays in the cache, clean). Reading a
// whole table that way is slow (Rocket's port has two reads in flight), but
// only the few lines that are in the cache need it. So this module watches
// the CPU's memory port and keeps one bit for each line of a region of
// 2^RW lines: set when a whole line is read (the cache may have it now, and
// may write it later without telling anyone), cleared when the line is
// written back. Bits may be set for nothing, never clear wrongly:
// - reads shorter than a line (ours, other DMA) give the cache nothing;
// - after a write-back the cache has the line at most shared, and must read
//   it again before it writes to it;
// - our bit is cleared before our read is sent, so a line the CPU fetches
//   after our probe sets it again; a set wins over a clear;
// - a clear may be dropped at any time (when two come together one is).
// UPGRADE = 1 is for hubs that let a cache write to a line it holds shared
// without reading memory again (SpinalHDL's Hub, used by NaxRiscv; Rocket's
// broadcast hub always reads). There the third rule fails, so a line keeps its
// bit when we read it: every read sets the bit, also a short one, and it comes
// after the write-back that our probe causes. The bit goes when the line is
// written back for another reason. Cleaning the same range again then reads
// the same lines again.
// The memory must answer writes in the order it took them (LiteDRAM does): at the
// end the module waits for as many answers as writes were on their way.
// Lines outside the region have no bit and are always read.
//
// Registers (cfg_reg = byte offset / 4 from 0xa0 in walker_litedram.v):
//   0 W  first address of the range (line-aligned)
//   1 W  number of lines: starts; must not be written while todo != 0
//   4 W  region address (aligned to its size): from now on the bits are kept;
//        set it before building the table. All bits start as set, which
//        takes 2^RW cycles; a start meanwhile waits.
//   todo   lines still to do, 0 when every write-back of the range is in DRAM
//   reads  lines read through the coherent port since the last start
// The CPU must have finished its writes to the range (fence) and make no new
// ones until todo is 0; it may read it.
module walk_clean #(
    parameter RW = 15,                  // log2(lines in the region): 2 MiB
    parameter UPGRADE = 0               // the hub grants writes without a memory read
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        cfg_we,
    input  wire [2:0]  cfg_reg,
    input  wire [31:0] cfg_wdata,
    output wire [31:0] todo,
    output reg  [31:0] reads,
    // the CPU's memory port (AXI), watched: one pulse for each handshake
    input  wire        m_ar,
    input  wire [31:0] m_ar_addr,
    input  wire        m_ar_line,       // the read is a whole line
    input  wire        m_aw,
    input  wire [31:0] m_aw_addr,
    input  wire        m_b,
    // coherent reads of 8 bytes, ids 2 and 3 (Rocket's port keeps one read
    // in flight for even ids and one for odd ids)
    output reg         ar_valid,
    input  wire        ar_ready,
    output reg  [31:0] ar_addr,
    output reg  [2:0]  ar_id,
    input  wire        r_valid,
    input  wire [2:0]  r_id
);
    reg             on, init;
    reg  [25-RW:0]  region;
    reg  [RW-1:0]   init_a;
    function inside(input [25:0] line); inside = on && line[25:RW] == region; endfunction

    // ------------------------------------------------ the watched port
    reg             ar_q, aw_q, b_q;
    reg  [25:0]     ar_l, aw_l;
    always @(posedge clk) begin
        ar_q <= !rst && m_ar && (m_ar_line || UPGRADE != 0);
        aw_q <= !rst && m_aw;
        b_q <= !rst && m_b;
        ar_l <= m_ar_addr[31:6];
        aw_l <= m_aw_addr[31:6];
    end
    reg  [7:0]      aw_out;             // writes without an answer yet
    always @(posedge clk) aw_out <= rst ? 8'd0 : aw_out + aw_q - b_q;

    // ------------------------------------------------ the bits
    // port A only sets, port B clears and reads. B's read may collide with a
    // set: the CPU then fetches the line just now, so it had no dirty copy,
    // and either answer is right.
    (* ram_style = "block" *) reg bits [0:(1<<RW)-1];
    reg             bit_b;
    wire            set = ar_q && inside(ar_l);
    wire            b_en, b_we, b_d;
    wire [RW-1:0]   b_a;
    always @(posedge clk) if (set) bits[ar_l[RW-1:0]] <= 1'b1;
    always @(posedge clk) if (b_en) begin
        if (b_we) bits[b_a] <= b_d;
        else bit_b <= bits[b_a];
    end

    // ------------------------------------------------ the scan
    reg             run, drain;
    reg  [25:0]     first, p;           // next line to look up
    reg  [25:0]     scan;               // lines not looked up yet
    reg  [25:0]     left;               // lines not done
    reg  [7:0]      owed;
    reg             s1_v, s1_in;        // a line whose bit is on bit_b
    reg  [25:0]     s1_l;
    reg             rq_v, rq_c;         // a line to read; its bit is cleared
    reg  [25:0]     rq_l;
    reg  [1:0]      fly;                // reads in flight, by id
    wire            hit = bit_b || !s1_in;
    wire            s1_go = s1_v && (!hit || !rq_v);
    wire            do_aw = aw_q && inside(aw_l) && !init;
    wire            do_clr = !do_aw && !init && rq_v && !rq_c;
    wire            do_rd = !do_aw && !init && !do_clr && run && scan != 0 && (!s1_v || s1_go);
    wire            same = set && ar_l[RW-1:0] == b_a;       // a set wins
    assign b_a = init ? init_a : do_aw ? aw_l[RW-1:0] : do_clr ? rq_l[RW-1:0] : p[RW-1:0];
    assign b_we = init || do_aw || do_clr;
    assign b_d = init;
    assign b_en = do_rd || init || ((do_aw || (do_clr && inside(rq_l))) && !same);
    wire            slot = !ar_valid || ar_ready;
    wire            send = rq_v && rq_c && slot && fly != 2'b11;
    wire            back = r_valid && r_id[2:1] == 2'b01;
    assign todo = !run ? 32'd0 : left == 0 ? 32'd1 : {6'd0, left};

    always @(posedge clk) begin
        if (rst) begin
            on <= 1'b0; init <= 1'b0; run <= 1'b0; drain <= 1'b0;
            s1_v <= 1'b0; rq_v <= 1'b0; ar_valid <= 1'b0; fly <= 2'b00;
            scan <= 26'd0; left <= 26'd0; reads <= 32'd0;
        end else begin
            if (cfg_we && cfg_reg == 3'd0) first <= cfg_wdata[31:6];
            if (cfg_we && cfg_reg == 3'd4) begin
                region <= cfg_wdata[31:RW+6];
                on <= 1'b1;
                init <= 1'b1;
                init_a <= {RW{1'b0}};
            end else if (init) begin
                init_a <= init_a + 1'b1;
                if (&init_a) init <= 1'b0;
            end
            if (do_rd) begin
                p <= p + 1'b1;
                scan <= scan - 1'b1;
                s1_l <= p;
                s1_in <= inside(p);
            end
            s1_v <= do_rd || (s1_v && !s1_go);
            if (s1_go && hit) begin
                rq_v <= 1'b1;
                rq_c <= UPGRADE != 0;   // 1: nothing to clear
                rq_l <= s1_l;
            end else if (send) rq_v <= 1'b0;
            if (do_clr) rq_c <= 1'b1;
            if (slot) ar_valid <= send;
            if (send) begin
                ar_addr <= {rq_l, 6'd0};
                ar_id <= {2'b01, fly[0]};
                fly[fly[0]] <= 1'b1;
                reads <= reads + 1'b1;
            end
            if (back) fly[r_id[0]] <= 1'b0;
            left <= left - (s1_go && !hit) - back;
            // every line is looked up, and ours are answered: what else was on
            // its way to DRAM when we skipped it must have arrived too
            if (run && !drain && left == 0) begin
                drain <= 1'b1;
                owed <= aw_out + aw_q - b_q;
            end else if (drain) begin
                if (b_q && owed != 0) owed <= owed - 1'b1;
                if (owed == 0) begin
                    drain <= 1'b0;
                    run <= 1'b0;
                end
            end
            if (cfg_we && cfg_reg == 3'd1) begin
                run <= 1'b1;
                p <= first;
                scan <= cfg_wdata[25:0];
                left <= cfg_wdata[25:0];
                reads <= 32'd0;
            end
        end
    end
endmodule
