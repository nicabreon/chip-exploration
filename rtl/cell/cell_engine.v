// Task engine of one cell (stage 3, cell v0).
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
// Task configuration, two 32-bit words per task (cfg_addr = 2*task + word):
//   word 0: [1:0] kind (0 off, 1 MACV, 2 ADDV, 3 SEND)  [6:2] n
//           [9:7] lanes  [13:10] acc_base  [25:14] count
//           [29:26] next task  [30] next enabled
//   word 1: [13:0] SRAM byte address of the stream  [18:14] dx  [23:19] dy
//           [27:24] dtask  [28] mcast  [29] clear the accumulators sent
module cell_engine #(
    parameter FW = 47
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
    input  wire [4:0]    cfg_addr,
    input  wire [31:0]   cfg_wdata,
    // SRAM read port (synchronous, 128-bit lines)
    output reg           sram_re,
    output reg  [9:0]    sram_raddr,
    input  wire [127:0]  sram_rdata,
    // events, for measurement
    output reg           ev_mac,
    output reg           ev_add
);
    localparam K_OFF = 2'd0, K_MACV = 2'd1, K_ADDV = 2'd2, K_SEND = 2'd3;
    localparam S_IDLE = 2'd0, S_MAC = 2'd1, S_SEND = 2'd2;
    wire gclk;  // clock of every register here (see cell_cg at the end)

    // ---- configuration --------------------------------------------------
    // The words themselves have no reset; a task exists once its word 0
    // has been written since reset, so an unwritten entry is never run.
    reg [31:0] cw0 [0:15];
    reg [31:0] cw1 [0:15];
    reg [15:0] en;
    always @(posedge gclk) begin
        if (cfg_we & ~cfg_addr[0]) cw0[cfg_addr[4:1]] <= cfg_wdata;
        if (cfg_we &  cfg_addr[0]) cw1[cfg_addr[4:1]] <= cfg_wdata;
    end
    always @(posedge gclk) begin
        if (rst) en <= 16'd0;
        else if (cfg_we & ~cfg_addr[0]) en[cfg_addr[4:1]] <= 1'b1;
    end

    // ---- run-time state per task -----------------------------------------
    reg [11:0] seen [0:15];
    reg [13:0] ptr  [0:15];
    reg [3:0]  idx  [0:15];
    reg [3:0]  sig  [0:15];
    reg [15:0] done;

    // ---- accumulators ----------------------------------------------------
    reg [31:0] acc [0:15];

    // ---- engine state ----------------------------------------------------
    reg [1:0]  state;
    reg [3:0]  cur;        // task being run
    reg [31:0] xw;         // token being consumed by MACV
    reg [3:0]  i;
    reg [2:0]  lane;
    reg [13:0] p;          // stream pointer
    reg [9:0]  line;       // line in sram_rdata
    reg        line_ok;

    // Fields of the current task.
    wire [31:0] c0 = cw0[cur];
    wire [31:0] c1 = cw1[cur];
    wire [4:0]  c_n     = c0[6:2];
    wire [2:0]  c_lanes = c0[9:7];
    wire [3:0]  c_base  = c0[13:10];
    wire        c_send_host = (c1[27:24] == 4'd15);

    // Fields of the task named by the incoming token.
    wire [3:0]  tt  = tin_flit[35:32];
    wire [31:0] t0  = cw0[tt];
    wire [31:0] t1  = cw1[tt];

    // A SEND task ready to run: all its signals have arrived.
    reg  [15:0] send_ready;
    integer r;
    always @* begin
        for (r = 0; r < 16; r = r + 1)
            send_ready[r] = en[r] & (cw0[r][1:0] == K_SEND) & ~done[r]
                          & (cw0[r][25:14] == {8'd0, sig[r]});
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

    // Token dispatch happens in IDLE when no SEND is waiting.
    assign tin_ready = (state == S_IDLE) & ~any_send;
    wire take = tin_valid & tin_ready;

    // MAC operands.
    wire        hit = line_ok & (line == p[13:4]);
    wire [7:0]  wb  = sram_rdata[{p[3:0], 3'b000} +: 8];
    wire [7:0]  xb  = xw[{lane[1:0], 3'b000} +: 8];
    wire signed [15:0] prod = $signed(xb) * $signed(wb);
    wire [3:0]  ai  = c_base + i;
    wire        last_i    = ({1'b0, i} == c_n - 5'd1);
    wire        last_lane = (lane == c_lanes - 3'd1);

    // A SEND to another cell goes out through the router.
    assign tout_valid = (state == S_SEND) & ~c_send_host;
    assign tout_flit  = {c1[28], c1[23:19], c1[18:14], c1[27:24], acc[ai]};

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
    wire prefetch = hit & (p[3:0] == 4'hf) & ~(last_i & last_lane);
    always @* begin
        sram_re    = (state == S_MAC) & (~hit | prefetch);
        sram_raddr = hit ? p[13:4] + 10'd1 : p[13:4];
    end

    always @(posedge gclk) begin
        hout_valid <= 1'b0;
        ev_mac     <= 1'b0;
        ev_add     <= 1'b0;
        if (rst) begin
            state   <= S_IDLE;
            line_ok <= 1'b0;
            done    <= 16'd0;
            for (k = 0; k < 16; k = k + 1) begin
                seen[k] <= 12'd0;
                idx[k]  <= 4'd0;
                sig[k]  <= 4'd0;
                acc[k]  <= 32'd0;
            end
        end else begin
            case (state)
                S_IDLE: begin
                    if (any_send) begin
                        state <= S_SEND;
                        cur   <= send_pick;
                        i     <= 4'd0;
                    end else if (take) begin
                        case (en[tt] ? t0[1:0] : K_OFF)
                            K_MACV: begin
                                state <= S_MAC;
                                cur   <= tt;
                                xw    <= tin_flit[31:0];
                                i     <= 4'd0;
                                lane  <= 3'd0;
                                p     <= (seen[tt] == 12'd0) ? t1[13:0] : ptr[tt];
                            end
                            K_ADDV: begin
                                acc[t0[13:10] + idx[tt]] <= acc[t0[13:10] + idx[tt]] + tin_flit[31:0];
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
                        acc[ai] <= acc[ai] + {{16{prod[15]}}, prod};
                        ev_mac  <= 1'b1;
                        p       <= p + 14'd1;
                        if (last_i) begin
                            i    <= 4'd0;
                            lane <= lane + 3'd1;
                        end else begin
                            i <= i + 4'd1;
                        end
                        if (last_i && last_lane) begin
                            state    <= S_IDLE;
                            ptr[cur] <= p + 14'd1;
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
                            hout_data  <= acc[ai];
                        end
                        if (c1[29]) acc[ai] <= 32'd0;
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
    // configuration write, no token waiting, no SEND ready, no work in
    // progress, and no one-cycle output pulse to clear.
    wire awake = rst | cfg_we | tin_valid | any_send | (state != S_IDLE)
               | hout_valid | ev_mac | ev_add;
    cell_cg cg (.clk(clk), .en(awake), .gclk(gclk));
endmodule
