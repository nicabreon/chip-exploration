// SPDX-License-Identifier: Apache-2.0
// Batches for the walker (rtl/ref/walker.v): the core gives one command for a
// whole array of GETs instead of two register accesses for each. The engine
// reads the keys and the bucket numbers from memory, feeds the walker, puts
// the values back in query order and writes them to memory.
//
// Memory is reached through an AXI4 master, meant for the CPU's coherent DMA
// port: the three arrays need no cache flush. (The table does: the walker
// itself reads DRAM directly.) Arrays are physical addresses, 64-byte
// aligned, of 32-bit words: key[n], bucket[n], value[n]; a value is 0 if the
// key was not found. Reads are whole lines, so up to 60 bytes past the end of
// key and bucket are read; writes touch only value[0..n-1].
//
// Registers (cfg_*, word index): 0 key array, 1 bucket array, 2 value array,
// 3 number of GETs n: starts the batch if n > 0. The walker's table shape
// must be set, and it must have no GET of the core's outstanding.
// done_n counts the values that are in memory, in order (multiples of 16
// until the end); busy falls when all are.
//
// Two lines of each query array are buffered (the next is fetched while one
// is used), and two lines of values are collected, because GETs finish out
// of order.
module walk_batch (
    input  wire        clk,
    input  wire        rst,
    input  wire        cfg_we,
    input  wire [1:0]  cfg_reg,
    input  wire [31:0] cfg_wdata,
    output reg         busy,
    output wire [31:0] done_n,
    // the walker's registers, driven while busy; go: a GET starts, whoever
    // starts it (the walker tags GETs 0, 1, 2 ... from reset)
    output wire        mm_en,
    output wire        mm_we,
    output wire [7:0]  mm_addr,
    output wire [31:0] mm_wdata,
    input  wire [31:0] mm_rdata,
    input  wire        mm_wait,
    input  wire        go,
    // AXI4 master, 64 bits: bursts of 8 beats
    output reg         ar_valid,
    input  wire        ar_ready,
    output reg  [31:0] ar_addr,
    output reg  [2:0]  ar_id,           // 0 keys, 1 bucket numbers
    input  wire        r_valid,
    output wire        r_ready,
    input  wire [63:0] r_data,
    input  wire [2:0]  r_id,
    output reg         aw_valid,
    input  wire        aw_ready,
    output reg  [31:0] aw_addr,
    output wire        w_valid,
    input  wire        w_ready,
    output wire [63:0] w_data,
    output wire [7:0]  w_strb,
    output wire        w_last,
    input  wire        b_valid,
    output wire        b_ready
);
    reg [25:0] ka, ba, va;              // line addresses
    reg [31:0] n, seq, seq0;
    wire [28:0] lines = ({1'b0, n} + 33'd15) >> 4;
    wire       begin_ = cfg_we && cfg_reg == 2'd3 && cfg_wdata != 0 && !busy;

    // ------------------------------------------------ query lines
    // two lines of 8 beats. Not in block RAM: a word may be used in the cycle
    // after it was written, and a block RAM (which reads at the clock edge
    // itself) then gives the old word. Vivado chose one, warned (Synth 8-6430),
    // and about one GET in 1.4 million got the key of 32 GETs before.
    (* ram_style = "distributed" *) reg [63:0] kbuf [0:15];
    (* ram_style = "distributed" *) reg [63:0] bbuf [0:15];
    reg [28:0] kl, bl;                  // lines asked for
    reg [31:0] kbeats, bbeats;          // beats received
    reg [31:0] issued;                  // GETs given to the walker
    wire need_k = busy && kl < lines && kl - issued[31:4] < 2;
    wire need_b = busy && bl < lines && bl - issued[31:4] < 2;
    assign r_ready = 1'b1;              // room was reserved before asking
    always @(posedge clk) begin
        if (r_valid && r_id == 3'd0) kbuf[kbeats[3:0]] <= r_data;
        if (r_valid && r_id == 3'd1) bbuf[bbeats[3:0]] <= r_data;
    end
    wire [63:0] kpair = kbuf[issued[4:1]];
    wire [63:0] bpair = bbuf[issued[4:1]];
    wire [31:0] key_now = issued[0] ? kpair[63:32] : kpair[31:0];
    wire [31:0] bkt_now = issued[0] ? bpair[63:32] : bpair[31:0];
    wire have = {kbeats, 1'b0} > {1'b0, issued} && {bbeats, 1'b0} > {1'b0, issued};

    // ------------------------------------------------ to and from the walker
    // a read of a result may wait inside the walker while GETs go on being
    // written; a read takes the register port before a write
    reg [4:0]  out;                     // GETs in the walker, at most 16
    reg        fs;                      // 0 key next, 1 bucket number next
    reg [1:0]  rs;                      // 0 ask tag, 1 tag, 2 ask value, 3 value
    reg [31:0] tag;
    reg [28:0] wl;                      // value lines written
    wire feed_ok = busy && issued < n && have && out < 5'd16 && issued - {wl[27:0], 4'd0} < 32;
    wire rreq = (rs == 2'd0 && out != 0) || rs == 2'd2;
    wire wreq = fs || feed_ok;
    assign mm_en = busy && (rreq || wreq);
    assign mm_we = !rreq;
    assign mm_addr = rreq ? (rs[1] ? 8'h24 : 8'h20) : (fs ? 8'h14 : 8'h10);
    assign mm_wdata = fs ? bkt_now : key_now;
    wire feed = busy && wreq && !rreq;
    wire took = busy && rs == 2'd3 && !mm_wait;     // a value is here

    // ------------------------------------------------ value lines
    (* ram_style = "distributed" *) reg [31:0] vlo [0:15];     // values of even queries
    (* ram_style = "distributed" *) reg [31:0] vhi [0:15];     // and odd ones
    reg [31:0] vok;
    wire [4:0] slot = tag[4:0] - seq0[4:0];
    always @(posedge clk) begin
        if (took && !slot[0]) vlo[slot[4:1]] <= mm_rdata;
        if (took && slot[0]) vhi[slot[4:1]] <= mm_rdata;
    end
    // the words of the current line that belong to the batch
    wire [31:0] left = n - {wl[27:0], 4'd0};
    wire [15:0] part = left >= 16 ? 16'hffff : ~(16'hffff << left[3:0]);
    wire [15:0] vline = wl[0] ? vok[31:16] : vok[15:0];
    wire        full = busy && wl < lines && (vline | ~part) == 16'hffff;
    reg         wact;
    reg [2:0]   wb;
    reg [28:0]  bdone;
    assign w_valid = wact;
    assign w_data = {vhi[{wl[0], wb}], vlo[{wl[0], wb}]};
    assign w_strb = {{4{part[{wb, 1'b1}]}}, {4{part[{wb, 1'b0}]}}};
    assign w_last = wb == 3'd7;
    assign b_ready = 1'b1;
    assign done_n = busy ? {bdone[27:0], 4'd0} : n;
    wire line_out = wact && w_ready && w_last;

    always @(posedge clk) begin
        if (rst) begin
            busy <= 1'b0;
            ar_valid <= 1'b0;
            aw_valid <= 1'b0;
            wact <= 1'b0;
            seq <= 32'd0;
            n <= 32'd0;
            out <= 5'd0;
            fs <= 1'b0;
            rs <= 2'd0;
        end else begin
            if (go) seq <= seq + 1'b1;
            if (cfg_we && !busy)
                case (cfg_reg)
                2'd0: ka <= cfg_wdata[31:6];
                2'd1: ba <= cfg_wdata[31:6];
                2'd2: va <= cfg_wdata[31:6];
                2'd3: n <= cfg_wdata;
                endcase
            if (begin_) begin
                busy <= 1'b1;
                seq0 <= seq;
                kl <= 0; bl <= 0; wl <= 0; bdone <= 0;
                kbeats <= 0; bbeats <= 0;
                issued <= 0;
                vok <= 32'd0;
            end
            // ask for lines, the array that is behind first
            if (!ar_valid || ar_ready) begin
                ar_valid <= need_k || need_b;
                if (need_k && (kl <= bl || !need_b)) begin
                    ar_addr <= {ka + kl[25:0], 6'd0};
                    ar_id <= 3'd0;
                    kl <= kl + 1'b1;
                end else if (need_b) begin
                    ar_addr <= {ba + bl[25:0], 6'd0};
                    ar_id <= 3'd1;
                    bl <= bl + 1'b1;
                end
            end
            if (r_valid && r_id == 3'd0) kbeats <= kbeats + 1'b1;
            if (r_valid && r_id == 3'd1) bbeats <= bbeats + 1'b1;
            // GETs
            if (feed) begin
                fs <= !fs;
                if (fs) issued <= issued + 1'b1;
            end
            out <= out + (feed && fs) - took;
            case (rs)
            2'd0: if (busy && rreq) rs <= 2'd1;
            2'd1: if (!mm_wait) begin
                tag <= mm_rdata;
                rs <= 2'd2;
            end
            2'd2: rs <= 2'd3;
            2'd3: if (!mm_wait) rs <= 2'd0;
            endcase
            if (took) vok[slot] <= 1'b1;
            // a full line of values
            if (aw_valid && aw_ready) aw_valid <= 1'b0;
            if (full && !wact && !aw_valid) begin
                aw_valid <= 1'b1;
                aw_addr <= {va + wl[25:0], 6'd0};
                wact <= 1'b1;
                wb <= 3'd0;
            end
            if (wact && w_ready) wb <= wb + 1'b1;
            if (line_out) begin
                wact <= 1'b0;
                wl <= wl + 1'b1;
                if (wl[0]) vok[31:16] <= 16'd0;
                else vok[15:0] <= 16'd0;
            end
            if (busy && b_valid) begin
                bdone <= bdone + 1'b1;
                if (bdone + 1'b1 == lines) busy <= 1'b0;
            end
        end
    end
endmodule
