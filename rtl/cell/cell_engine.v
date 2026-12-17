// SPDX-License-Identifier: Apache-2.0
// Task engine of one cell (cell v0.2; v0 in stage 3, v0.1 and v0.2 in
// stage 5).
//
// A cell runs tasks, not instructions. A token arriving on the local port
// names a task; the task decides what the token triggers:
//   MACV  each token carries `lanes` INT8 values; for every value x and
//         every i < n:  acc[acc_base + i] += x * w, where w is the next
//         byte of the task's weight stream in the SRAM. One token thus
//         triggers lanes * n multiply-accumulates.
//   ADDV  each token is a 32-bit value added to acc[acc_base + idx], idx
//         cycling through 0 .. n-1.
//   SEND  once it has received `count` signals, sends acc[acc_base + i],
//         i < n, as tokens to task dtask of cell (dx, dy); dtask 15 means
//         the host port instead of the network.
// MACV and ADDV complete after `count` tokens and may then signal one
// other task (usually the SEND that ships the result).
//
// One operation per cycle. The SRAM is read 128 bits at a time; its
// registered output is the read buffer, so a stream costs one read per 16
// bytes and stalls one cycle only when it jumps to another line.
//
// v0.1 keeps the behaviour of v0 and changes how it is built:
//   - a token register at the input, so no path runs from the router's
//     arbiter into the engine (one cycle more per token);
//   - the task table and the accumulators are small RAMs with one write
//     port and asynchronous reads (LUTRAM on an FPGA). What must be seen
//     for all tasks at once (is it a SEND, how many signals it waits for)
//     and which accumulators were written since reset live in flip-flops;
//   - the multiply-accumulate is its own module, cell_mac, which an FPGA
//     maps to a DSP block.
//
// v0.2 adds the kernel's mechanisms (stage 5, docs/kernel.md):
//   - region tag `own` (0 after reset: a free cell). A token is taken only
//     if it carries the cell's tag; any other token is dropped and counted
//     (ev_deny). Tokens the cell sends carry its tag.
//   - budget: when limited, every MAC spends one unit; once none is left
//     the engine stops: it abandons its task, sends nothing, and drops
//     every token that reaches it, so the network keeps flowing.
//   The scrub (zero the SRAM, reset the engine) is in cell_top.v.
//
// Vector engine (stage 6, docs/pembanding.md): parameter L, the MAC lanes.
// L = 1 is cell v0.2. With L = 2, 4, 8 or 16, a MACV step multiplies one
// value x by L consecutive weight bytes of the stream in one cycle and
// updates L accumulators: one controller for L MACs. The accumulators are
// rows of L words. A MACV task then needs n a multiple of L, acc_base and
// the stream address multiples of L (not checked here: the loader's job).
// ev_mac still pulses once per MAC step, which is L MACs.
//
// Configuration addresses (cfg_addr, 6 bits):
//   0x00..0x1f  task words
//   0x20        region tag, wdata[3:0]
//   0x21        budget: wdata[31] limited, wdata[23:0] MACs left
//
// Task configuration, two 32-bit words per task (cfg_addr = 2*task + word):
//   word 0: [1:0] kind (0 off, 1 MACV, 2 ADDV, 3 SEND)  [6:2] n
//           [9:7] lanes  [13:10] acc_base  [25:14] count
//           [29:26] next task  [30] next enabled
//   word 1: [13:0] SRAM byte address of the stream  [18:14] dx  [23:19] dy
//           [27:24] dtask  [28] mcast  [29] clear the accumulators sent
module cell_engine #(
    parameter FW = 51,
    parameter L  = 1    // MAC lanes: 1, 2, 4, 8 or 16
) (
    input  wire          clk,
    input  wire          rst,
    // tokens from the router
    input  wire          tin_valid,
    input  wire [FW-1:0] tin_flit,
    output wire          tin_ready,
    // tokens to the router
    output wire          tout_valid,
    output wire [FW-1:0] tout_flit,
    input  wire          tout_ready,
    // results for the host
    output reg           hout_valid,
    output reg  [3:0]    hout_task,
    output reg  [3:0]    hout_index,
    output reg  [31:0]   hout_data,
    // task configuration
    input  wire          cfg_we,
    input  wire [5:0]    cfg_addr,
    input  wire [31:0]   cfg_wdata,
    // SRAM read port (synchronous, 128-bit lines)
    output reg           sram_re,
    output reg  [9:0]    sram_raddr,
    input  wire [127:0]  sram_rdata,
    // kernel mechanisms
    output reg  [3:0]    own,       // region tag
    output wire          stopped,   // budget spent
    output wire          busy,      // working, or a token arriving or waiting
    // events, for measurement
    output reg           ev_mac,
    output reg           ev_add,
    output reg           ev_deny
);
    localparam K_OFF = 2'd0, K_MACV = 2'd1, K_ADDV = 2'd2, K_SEND = 2'd3;
    localparam S_IDLE = 2'd0, S_MAC = 2'd1, S_SEND = 2'd2;
    localparam LL = (L == 16) ? 4 : (L == 8) ? 3 : (L == 4) ? 2 : (L == 2) ? 1 : 0;
    localparam ROWS = 16 / L;
    localparam [3:0] GM = 4'hf ^ (L - 1);  // clears the lane bits of an index
    wire gclk;  // clock of every register here (see cell_cg at the end)

    // ---- configuration --------------------------------------------------
    // The words themselves have no reset; a task exists once its word 0
    // has been written since reset, so an unwritten entry is never run.
    // Besides the table, word 0 leaves in flip-flops what the SEND check
    // needs for all tasks at once: whether the task is a SEND whose count
    // a 4-bit signal counter can reach, and the low 4 bits of that count.
    (* ram_style = "distributed" *) reg [31:0] cw0 [0:15];
    (* ram_style = "distributed" *) reg [31:0] cw1 [0:15];
    reg [15:0] en;
    reg [15:0] snd;
    reg [63:0] need;
    wire       cfg_task = cfg_we & ~cfg_addr[5];
    wire       cfg_w0 = cfg_task & ~cfg_addr[0];
    wire [3:0] cfg_t  = cfg_addr[4:1];
    always @(posedge gclk) begin
        if (cfg_w0)  cw0[cfg_t] <= cfg_wdata;
        if (cfg_task & cfg_addr[0]) cw1[cfg_t] <= cfg_wdata;
    end

    // ---- kernel registers -------------------------------------------------
    reg        blim;       // budget limited
    reg [23:0] bud;        // MACs left
    wire       ev_mac_now; // a MAC happens this cycle
    assign stopped = blim & (bud == 24'd0);
    always @(posedge gclk) begin
        if (rst) begin
            own  <= 4'd0;
            blim <= 1'b0;
        end else if (cfg_we & (cfg_addr == 6'h20)) begin
            own <= cfg_wdata[3:0];
        end else if (cfg_we & (cfg_addr == 6'h21)) begin
            blim <= cfg_wdata[31];
            bud  <= cfg_wdata[23:0];
        end else if (blim & ev_mac_now) begin
            bud <= (bud > L) ? bud - L : 24'd0;
        end
    end
    always @(posedge gclk) begin
        if (rst) en <= 16'd0;
        else if (cfg_w0) en[cfg_t] <= 1'b1;
        if (cfg_w0) begin
            snd[cfg_t]           <= (cfg_wdata[1:0] == K_SEND) & (cfg_wdata[25:18] == 8'd0);
            need[4*cfg_t +: 4]   <= cfg_wdata[17:14];
        end
    end

    // ---- run-time state per task -----------------------------------------
    reg [11:0] seen [0:15];
    reg [13:0] ptr  [0:15];
    reg [3:0]  idx  [0:15];
    reg [3:0]  sig  [0:15];
    reg [15:0] done;

    // ---- accumulators ----------------------------------------------------
    // A RAM of 16 words in rows of L; av marks the words written since
    // reset or since they were last sent with clearing. A word not marked
    // reads as 0.
    (* ram_style = "distributed" *) reg [32*L-1:0] accm [0:ROWS-1];
    reg [15:0] av;

    // ---- engine state ----------------------------------------------------
    reg [1:0]  state;
    reg [3:0]  cur;        // task being run
    reg [31:0] xw;         // token being consumed by MACV
    reg [3:0]  i;
    reg [2:0]  lane;
    reg [13:0] p;          // stream pointer
    reg [9:0]  line;       // line in sram_rdata
    reg        line_ok;

    // ---- token register --------------------------------------------------
    reg          tq_valid;
    reg [FW-1:0] tq_flit;

    // Fields of the current task.
    wire [31:0] c0 = cw0[cur];
    wire [31:0] c1 = cw1[cur];
    wire [4:0]  c_n     = c0[6:2];
    wire [2:0]  c_lanes = c0[9:7];
    wire [3:0]  c_base  = c0[13:10];
    wire        c_send_host = (c1[27:24] == 4'd15);

    // Fields of the task named by the waiting token.
    wire [3:0]  tt  = tq_flit[35:32];
    wire [31:0] t0  = cw0[tt];
    wire [31:0] t1  = cw1[tt];

    // A SEND task ready to run: all its signals have arrived.
    reg  [15:0] send_ready;
    integer r;
    always @* begin
        for (r = 0; r < 16; r = r + 1)
            send_ready[r] = en[r] & snd[r] & ~done[r] & (need[4*r +: 4] == sig[r]) & ~stopped;
    end
    reg [3:0] send_pick;
    integer s;
    always @* begin
        send_pick = 4'd0;
        for (s = 15; s >= 0; s = s - 1)
            if (send_ready[s]) send_pick = s;
    end
    integer k;
    wire any_send = |send_ready;

    // Token dispatch happens in IDLE when no SEND is waiting. The register
    // takes a new token whenever it is empty or its token leaves. A token
    // of another region, or any token while stopped, is taken and dropped.
    wire take = tq_valid & (state == S_IDLE) & ~any_send;
    wire tag_ok  = (tq_flit[FW-1 -: 4] == own) & (own != 4'd0);
    wire take_ok = take & tag_ok & ~stopped;
    assign tin_ready = ~tq_valid | take;
    always @(posedge gclk) begin
        if (rst) tq_valid <= 1'b0;
        else if (tin_ready) tq_valid <= tin_valid;
        if (tin_ready & tin_valid) tq_flit <= tin_flit;
    end
    wire [1:0] t_kind = en[tt] ? t0[1:0] : K_OFF;
    wire take_addv = take_ok & (t_kind == K_ADDV);

    // MAC operands.
    wire        hit = line_ok & (line == p[13:4]);
    wire [7:0]  xb  = xw[{lane[1:0], 3'b000} +: 8];
    wire [3:0]  ai  = c_base + i;
    wire        last_i    = ({1'b0, i} == c_n - 5'd1);             // SEND: one word a step
    wire        last_step = ({2'b0, i} + L == {1'b0, c_n});        // MACV: L words a step
    wire        last_lane = (lane == c_lanes - 3'd1);

    // One accumulator read port, a row of L words: the ADDV target's row
    // while dispatching, else the row of the current task's acc_base + i.
    wire [3:0]  addv_a = t0[13:10] + idx[tt];
    wire [3:0]  ra     = (state == S_IDLE) ? addv_a : ai;
    wire [3:0]  ra_row = ra & GM;          // first accumulator of the row
    wire [3:0]  ra_w   = ra & (L - 1);     // word within the row
    wire [32*L-1:0] row_raw = accm[ra >> LL];
    reg  [32*L-1:0] row;
    integer q;
    always @* begin
        for (q = 0; q < L; q = q + 1)
            row[32*q +: 32] = av[ra_row + q] ? row_raw[32*q +: 32] : 32'd0;
    end
    wire [31:0] acc_rd = row[32*ra_w +: 32];

    // L MACs: lane g multiplies x by weight byte (p & GM) + g of the line.
    wire [32*L-1:0] mac_row;
    genvar g;
    generate
        for (g = 0; g < L; g = g + 1) begin : lane_g
            wire [3:0] bi = (p[3:0] & GM) + g;
            cell_mac mac (.a(xb), .b(sram_rdata[{bi, 3'b000} +: 8]), .c(row[32*g +: 32]),
                          .p(mac_row[32*g +: 32]));
        end
    endgenerate

    // One accumulator write port: ADDV while dispatching, MAC while running.
    // The ADDV adder's inputs are held at 0 unless it is used, so it does
    // not toggle with every MAC (11% of the MAC energy on ASAP7 otherwise).
    wire        mac_we = (state == S_MAC) & hit & ~stopped;
    assign ev_mac_now = mac_we;
    wire        acc_we = ~rst & (take_addv | mac_we);
    wire [31:0] addv_sum = (acc_rd & {32{take_addv}}) + (tq_flit[31:0] & {32{take_addv}});
    reg  [32*L-1:0] acc_wd;
    always @* begin
        acc_wd = take_addv ? row_raw : mac_row;
        if (take_addv) acc_wd[32*ra_w +: 32] = addv_sum;
    end
    always @(posedge gclk)
        if (acc_we) accm[ra >> LL] <= acc_wd;

    // A SEND to another cell goes out through the router.
    assign tout_valid = (state == S_SEND) & ~c_send_host;
    assign tout_flit  = {own, c1[28], c1[23:19], c1[18:14], c1[27:24], acc_rd};

    // Completion of a MACV or ADDV task: count its token, maybe signal.
    task finish_token(input [3:0] t, input [31:0] w0);
        begin
            seen[t] <= seen[t] + 12'd1;
            if (seen[t] + 12'd1 == w0[25:14]) begin
                done[t] <= 1'b1;
                if (w0[30]) sig[w0[29:26]] <= sig[w0[29:26]] + 4'd1;
            end
        end
    endtask

    // SRAM reads are requested in the cycle they are needed and the line
    // arrives in the next: on a miss (one stall cycle), or ahead of time
    // while the last byte of the current line is being used.
    localparam [3:0] LAST_G = 16 - L;  // first byte of the line's last group
    wire prefetch = hit & ((p[3:0] & GM) == LAST_G) & ~(last_step & last_lane);
    always @* begin
        sram_re    = (state == S_MAC) & (~hit | prefetch);
        sram_raddr = hit ? p[13:4] + 10'd1 : p[13:4];
    end

    always @(posedge gclk) begin
        hout_valid <= 1'b0;
        ev_mac     <= 1'b0;
        ev_add     <= 1'b0;
        ev_deny    <= take & ~tag_ok & ~rst;
        if (rst) begin
            state   <= S_IDLE;
            line_ok <= 1'b0;
            done    <= 16'd0;
            av      <= 16'd0;
            for (k = 0; k < 16; k = k + 1) begin
                seen[k] <= 12'd0;
                idx[k]  <= 4'd0;
                sig[k]  <= 4'd0;
            end
        end else if (stopped && state != S_IDLE) begin
            state <= S_IDLE;  // budget spent: abandon the task
        end else begin
            case (state)
                S_IDLE: begin
                    if (any_send) begin
                        state <= S_SEND;
                        cur   <= send_pick;
                        i     <= 4'd0;
                    end else if (take_ok) begin
                        case (t_kind)
                            K_MACV: begin
                                state <= S_MAC;
                                cur   <= tt;
                                xw    <= tq_flit[31:0];
                                i     <= 4'd0;
                                lane  <= 3'd0;
                                p     <= (seen[tt] == 12'd0) ? t1[13:0] : ptr[tt];
                            end
                            K_ADDV: begin
                                av[addv_a] <= 1'b1;
                                idx[tt] <= ({1'b0, idx[tt]} == t0[6:2] - 5'd1) ? 4'd0 : idx[tt] + 4'd1;
                                ev_add  <= 1'b1;
                                finish_token(tt, t0);
                            end
                            default: ;  // a token for a task that takes none is dropped
                        endcase
                    end
                end

                S_MAC: begin
                    if (sram_re) begin
                        line    <= sram_raddr;
                        line_ok <= 1'b1;
                    end
                    if (hit) begin
                        for (k = 0; k < L; k = k + 1)
                            av[ai + k] <= 1'b1;
                        ev_mac <= 1'b1;
                        p      <= p + L;
                        if (last_step) begin
                            i    <= 4'd0;
                            lane <= lane + 3'd1;
                        end else begin
                            i <= i + L;
                        end
                        if (last_step && last_lane) begin
                            state    <= S_IDLE;
                            ptr[cur] <= p + L;
                            finish_token(cur, c0);
                        end
                    end
                end

                S_SEND: begin
                    if (c_send_host | tout_ready) begin
                        if (c_send_host) begin
                            hout_valid <= 1'b1;
                            hout_task  <= cur;
                            hout_index <= i;
                            hout_data  <= acc_rd;
                        end
                        if (c1[29]) av[ai] <= 1'b0;
                        if (last_i) begin
                            state     <= S_IDLE;
                            done[cur] <= 1'b1;
                        end else begin
                            i <= i + 4'd1;
                        end
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

    // The engine sleeps (no clock) while it has nothing to do: no reset, no
    // configuration write, no token arriving or waiting, no SEND ready, no
    // work in progress, and no one-cycle output pulse to clear.
    assign busy = tin_valid | tq_valid | any_send | (state != S_IDLE)
                | hout_valid | ev_mac | ev_add | ev_deny;
    cell_cg cg (.clk(clk), .en(rst | cfg_we | busy), .gclk(gclk));
endmodule

// acc + a * b for INT8 a and b: one multiply-accumulate. Its own module so
// that an FPGA puts it in one DSP block (P = C + A * B) instead of LUTs.
(* use_dsp = "yes" *)
module cell_mac (
    input  wire [7:0]  a,
    input  wire [7:0]  b,
    input  wire [31:0] c,
    output wire [31:0] p
);
    wire signed [15:0] prod = $signed(a) * $signed(b);
    assign p = c + {{16{prod[15]}}, prod};
endmodule
