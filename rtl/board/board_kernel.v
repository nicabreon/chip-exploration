// SPDX-License-Identifier: Apache-2.0
// Runs the kernel's script of `lautan-sim kernel-board` on a P x P
// cell_mesh over and over, and checks every run (stage 5, docs/kernel.md).
//
// The kernel's policy ran on the host and wrote the script; this sequencer
// is its hands. Commands (script.hex, 64 bits):
//   op 0  [55:48] cell, [44:32] address, [31:0] data: a configuration
//         write (programs, region tags, budgets, scrub commands)
//   op 1  [31:16] count, [15:0] first: inject those entries of inject.hex,
//         one per cycle when the column takes it, then wait until the mesh
//         is quiet (no flit, no work) for 8 cycles. Ends a phase.
//   op 2  wait until no cell is scrubbing; the cycles are reported
// One run: reset the mesh, run the script, check. A run passes when every
// result equals expect_rom.vh for its phase and cell, no other result
// appears, and the MACs, the denied tokens and the most cells stopped at
// the end of a phase equal the kernel's counts (params.vh).
//
// Compiled only with KERNEL defined (board_top.v picks the runner).
`ifdef KERNEL
`include "params.vh"
module board_kernel #(
    parameter P = `P,
    parameter FW = 51,
    parameter TIMEOUT = 200000
) (
    input  wire        clk,
    input  wire        rst,
    output reg  [31:0] runs,
    output reg  [31:0] fails,
    output reg  [31:0] last_cycles,    // cycles of the whole script
    output reg  [31:0] last_outputs,
    output reg  [31:0] last_errors,
    output reg  [31:0] last_denied,
    output reg  [31:0] last_macs,
    output reg  [31:0] last_stopped,
    output reg  [31:0] last_scrub,     // cycles of the last scrub wait
    output wire        running
);
    localparam NC = P * P;
    localparam NCMD = `NCMD, NINJ = `NINJ;
`include "expect_rom.vh"

    // ---- script -------------------------------------------------------
    reg [63:0] cmdm [0:NCMD-1];
    reg [63:0] injm [0:NINJ-1];
    initial begin
        $readmemh("script.hex", cmdm);
        $readmemh("inject.hex", injm);
    end

    // ---- mesh ---------------------------------------------------------
    reg              mesh_rst = 1'b1;
    reg              cfg_we = 1'b0;
    reg  [7:0]       cfg_cell = 8'd0;
    reg  [12:0]      cfg_addr = 13'd0;
    reg  [31:0]      cfg_wdata = 32'd0;
    wire [P-1:0]     hin_valid, hin_ready;
    wire [P*FW-1:0]  hin_flit;
    wire [NC-1:0]    hout_valid, ev_mac, ev_add, ev_sram, ev_deny, stopped;
    wire [NC*4-1:0]  hout_task, hout_index, link_xfer;
    wire [NC*32-1:0] hout_data;
    wire             mesh_busy, mesh_scrubbing;

    cell_mesh #(.W(P), .H(P), .FW(FW)) mesh (
        .clk(clk), .rst(mesh_rst),
        .cfg_we(cfg_we), .cfg_cell(cfg_cell), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .hin_valid(hin_valid), .hin_flit(hin_flit), .hin_ready(hin_ready),
        .hout_valid(hout_valid), .hout_task(hout_task), .hout_index(hout_index),
        .hout_data(hout_data), .link_xfer(link_xfer),
        .ev_mac(ev_mac), .ev_add(ev_add), .ev_sram(ev_sram), .ev_deny(ev_deny),
        .stopped(stopped), .busy(mesh_busy), .scrubbing(mesh_scrubbing)
    );

    // ---- sequence -----------------------------------------------------
    localparam S_RESET = 3'd0, S_FETCH = 3'd1, S_EXEC = 3'd2, S_INJECT = 3'd3,
               S_DRAIN = 3'd4, S_SCRUB = 3'd5, S_END = 3'd6;
    reg [2:0]  state = S_RESET;
    reg [15:0] pc = 16'd0;
    reg [63:0] cmd_q = 64'd0;
    reg [1:0]  phase = 2'd0;
    reg [3:0]  k = 4'd0;
    reg [31:0] wait_cycles = 32'd0;
    assign running = (state != S_RESET) && (state != S_END);

    wire [3:0]  op      = cmd_q[63:60];
    wire        exec_run = (state == S_EXEC) && (op == 4'd1) && (pc < NCMD);

    // Injection: one list pointer; inj_q always holds injm[iptr].
    reg  [15:0] iptr = 16'd0, iend = 16'd0;
    reg  [63:0] inj_q = 64'd0;
    wire        injecting = (state == S_INJECT) && (iptr < iend);
    wire [7:0]  icol = inj_q[63:56];
    genvar g;
    generate
        for (g = 0; g < P; g = g + 1) begin : col
            assign hin_valid[g] = injecting && (icol == g);
            assign hin_flit[g*FW +: FW] = inj_q[FW-1:0];
        end
    endgenerate
    wire        accept = |(hin_valid & hin_ready);
    wire [15:0] ip_next = iptr + {15'd0, accept};
    always @(posedge clk) begin
        if (exec_run) begin
            iptr  <= cmd_q[15:0];
            iend  <= cmd_q[15:0] + cmd_q[31:16];
            inj_q <= injm[cmd_q[15:0]];
        end else begin
            iptr  <= ip_next;
            inj_q <= injm[ip_next];
        end
    end

    // Checking: each cell's results against its own expected results of the
    // current phase. Cells that never have results reduce to "any result is
    // an error".
    reg  [NC*64-1:0] got = {NC*64{1'b0}};
    wire [NC-1:0]    ok, bad;
    generate
        for (g = 0; g < NC; g = g + 1) begin : chk
            localparam [7:0] C = g;
            wire [3:0]  t = hout_task[4*g +: 4];
            wire [3:0]  i = hout_index[4*g +: 4];
            wire [32:0] e = expect_rom({phase, C, t[1:0], i});
            assign ok[g]  = hout_valid[g] && t[3:2] == 2'b10 && e[32]
                         && e[31:0] == hout_data[32*g +: 32] && !got[64*g + 16*t[1:0] + i];
            assign bad[g] = hout_valid[g] && !ok[g];
        end
    endgenerate

    function [15:0] popcount(input [NC-1:0] v);
        integer b;
        begin
            popcount = 16'd0;
            for (b = 0; b < NC; b = b + 1) popcount = popcount + v[b];
        end
    endfunction

    reg [31:0] cycles, outputs, errors, macs, denied, stop_max;
    integer n;

    always @(posedge clk) begin
        cfg_we <= 1'b0;
        if (rst) begin
            state <= S_RESET;
            k     <= 4'd0;
            runs  <= 32'd0;
            fails <= 32'd0;
            last_cycles <= 32'd0; last_outputs <= 32'd0; last_errors <= 32'd0;
            last_denied <= 32'd0; last_macs <= 32'd0; last_stopped <= 32'd0;
            last_scrub  <= 32'd0;
            mesh_rst <= 1'b1;
        end else begin
            if (state != S_RESET) begin
                cycles  <= cycles + 1;
                outputs <= outputs + popcount(hout_valid);
                errors  <= errors + popcount(bad);
                macs    <= macs + popcount(ev_mac);
                denied  <= denied + popcount(ev_deny);
                for (n = 0; n < NC; n = n + 1)
                    if (ok[n]) got[64*n + 16*hout_task[4*n +: 2] + hout_index[4*n +: 4]] <= 1'b1;
            end
            case (state)
                S_RESET: begin
                    mesh_rst <= 1'b1;
                    pc <= 16'd0; phase <= 2'd0;
                    cycles <= 0; outputs <= 0; errors <= 0; macs <= 0; denied <= 0;
                    stop_max <= 0;
                    k <= k + 4'd1;
                    if (k == 4'd7) begin
                        mesh_rst <= 1'b0;
                        state    <= S_FETCH;
                        k        <= 4'd0;
                    end
                end

                S_FETCH: begin
                    cmd_q <= cmdm[pc];
                    state <= (pc == NCMD) ? S_END : S_EXEC;
                end

                S_EXEC: begin
                    wait_cycles <= 32'd0;
                    case (op)
                        4'd0: begin
                            cfg_we    <= 1'b1;
                            cfg_cell  <= cmd_q[55:48];
                            cfg_addr  <= cmd_q[44:32];
                            cfg_wdata <= cmd_q[31:0];
                            pc    <= pc + 16'd1;
                            state <= S_FETCH;
                        end
                        4'd1: begin
                            got   <= {NC*64{1'b0}};
                            state <= S_INJECT;
                        end
                        default: state <= S_SCRUB;
                    endcase
                end

                S_INJECT: begin
                    wait_cycles <= wait_cycles + 1;
                    if (iptr == iend) begin
                        state <= S_DRAIN;
                        k     <= 4'd0;
                    end
                    if (wait_cycles == TIMEOUT) state <= S_END;
                end

                S_DRAIN: begin
                    wait_cycles <= wait_cycles + 1;
                    k <= mesh_busy ? 4'd0 : k + 4'd1;
                    if (k == 4'd7) begin
                        if (popcount(stopped) > stop_max) stop_max <= popcount(stopped);
                        phase <= phase + 2'd1;
                        pc    <= pc + 16'd1;
                        state <= S_FETCH;
                        k     <= 4'd0;
                    end
                    if (wait_cycles == TIMEOUT) state <= S_END;
                end

                S_SCRUB: begin
                    wait_cycles <= wait_cycles + 1;
                    if (!mesh_scrubbing && wait_cycles > 2) begin
                        last_scrub <= wait_cycles;
                        pc    <= pc + 16'd1;
                        state <= S_FETCH;
                    end
                    if (wait_cycles == TIMEOUT) state <= S_END;
                end

                S_END: begin
                    runs <= runs + 32'd1;
                    if (pc != NCMD || errors != 0 || outputs != `NEXP || macs != `MACS
                        || denied != `DENIED || stop_max != `STOPPED)
                        fails <= fails + 32'd1;
                    last_cycles  <= cycles;
                    last_outputs <= outputs;
                    last_errors  <= errors;
                    last_denied  <= denied;
                    last_macs    <= macs;
                    last_stopped <= stop_max;
                    state <= S_RESET;
                    k     <= 4'd0;
                end

                default: state <= S_RESET;
            endcase
        end
    end
endmodule
`endif
