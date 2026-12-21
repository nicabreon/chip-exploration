// SPDX-License-Identifier: Apache-2.0
// Runs the AI layer image of `lautan-sim rtl-layer` on a P x P cell_mesh
// over and over, and checks every run (stage 4, docs/cell-board.md).
//
// One run: reset the mesh, write the configuration (cfg.hex), inject each
// column's activation flits (inject.hex) at the top row, and watch the
// mesh until every expected result has arrived. A run passes when every
// result equals expect_table.hex, no other result appears, and the link
// crossings and MACs equal the simulator's counts (params.vh). The image
// files are read with $readmemh from the working directory.
//
// Not compiled with KERNEL defined (stage 5 uses board_kernel.v).
`ifndef KERNEL
`include "params.vh"
module board_runner #(
    parameter P = `P,
    parameter FW = 51,
    parameter TIMEOUT = 100000
) (
    input  wire        clk,
    input  wire        rst,
    output reg  [31:0] runs,
    output reg  [31:0] fails,
    output reg  [31:0] last_cycles,   // cycles from the first injection to the last result
    output reg  [31:0] last_outputs,
    output reg  [31:0] last_errors,
    output reg  [31:0] last_links,
    output reg  [31:0] last_macs,
    output wire        running
);
    localparam NC = P * P;
    localparam NCFG = `NCFG, NINJ = `NINJ, IPC = `INJ_PER_COL, NEXP = `NEXP;

    // ---- image --------------------------------------------------------
    reg [63:0] cfgm [0:NCFG-1];
    reg [63:0] injm [0:NINJ-1];
    reg [32:0] expt [0:P*64-1];
    initial begin
        $readmemh("cfg.hex", cfgm);
        $readmemh("inject.hex", injm);
        $readmemh("expect_table.hex", expt);
    end

    // ---- mesh ---------------------------------------------------------
    reg              mesh_rst = 1'b1;
    reg              cfg_we = 1'b0;
    reg  [7:0]       cfg_cell = 8'd0;
    reg  [12:0]      cfg_addr = 13'd0;
    reg  [31:0]      cfg_wdata = 32'd0;
    wire [P-1:0]     hin_valid, hin_ready;
    wire [P*FW-1:0]  hin_flit;
    wire [NC-1:0]    hout_valid, ev_mac, ev_add, ev_sram;
    wire [NC*4-1:0]  hout_task, hout_index, link_xfer;
    wire [NC*32-1:0] hout_data;

    cell_mesh #(.W(P), .H(P), .FW(FW)) mesh (
        .clk(clk), .rst(mesh_rst),
        .cfg_we(cfg_we), .cfg_cell(cfg_cell), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .hin_valid(hin_valid), .hin_flit(hin_flit), .hin_ready(hin_ready),
        .hout_valid(hout_valid), .hout_task(hout_task), .hout_index(hout_index),
        .hout_data(hout_data), .link_xfer(link_xfer),
        .ev_mac(ev_mac), .ev_add(ev_add), .ev_sram(ev_sram)
    );

    // ---- sequence -----------------------------------------------------
    localparam S_RESET = 2'd0, S_CFG = 2'd1, S_RUN = 2'd2, S_END = 2'd3;
    reg [1:0]  state = S_RESET;
    reg [15:0] k = 16'd0;
    reg [63:0] cfg_q = 64'd0;
    reg        cfg_q_valid = 1'b0;
    assign running = (state == S_RUN);

    // Injection: column x sends entries x*IPC .. x*IPC + IPC-1 in order.
    reg [15:0] iptr [0:P-1];
    genvar g;
    generate
        for (g = 0; g < P; g = g + 1) begin : col
            assign hin_valid[g] = running && (iptr[g] < (g + 1) * IPC);
            assign hin_flit[g*FW +: FW] = injm[iptr[g]][FW-1:0];
        end
    endgenerate

    // Checking: results may only come from column 0, one row per cell.
    reg  [P*64-1:0] got = {P*64{1'b0}};
    reg  [P-1:0]    row_ok, row_bad;
    reg  [NC-1:0]   stray;
    integer y, c;      // combinational loops
    integer n, m;      // clocked loops
    always @* begin
        for (y = 0; y < P; y = y + 1) begin : check
            reg [3:0]  t, i;
            reg [8:0]  key;
            t   = hout_task[4*(y*P) +: 4];
            i   = hout_index[4*(y*P) +: 4];
            key = y * 64 + t[1:0] * 16 + i;
            row_ok[y]  = hout_valid[y*P] && t[3:2] == 2'b10 && expt[key][32]
                       && expt[key][31:0] == hout_data[32*(y*P) +: 32] && !got[key];
            row_bad[y] = hout_valid[y*P] && !row_ok[y];
        end
        for (c = 0; c < NC; c = c + 1)
            stray[c] = hout_valid[c] && (c % P != 0);
    end

    function [7:0] popcount(input [NC*4-1:0] v);
        integer b;
        begin
            popcount = 8'd0;
            for (b = 0; b < NC * 4; b = b + 1) popcount = popcount + v[b];
        end
    endfunction

    reg [31:0] cycles, outputs, errors, links, macs, last_out;

    always @(posedge clk) begin
        if (rst) begin
            state <= S_RESET;
            k     <= 16'd0;
            runs  <= 32'd0;
            fails <= 32'd0;
            last_cycles <= 32'd0; last_outputs <= 32'd0; last_errors <= 32'd0;
            last_links  <= 32'd0; last_macs    <= 32'd0;
            mesh_rst <= 1'b1;
            cfg_we   <= 1'b0;
        end else begin
            case (state)
                S_RESET: begin
                    mesh_rst <= 1'b1;
                    cfg_we   <= 1'b0;
                    got      <= {P*64{1'b0}};
                    cycles <= 0; outputs <= 0; errors <= 0; links <= 0; macs <= 0; last_out <= 0;
                    for (n = 0; n < P; n = n + 1) iptr[n] <= n * IPC;
                    k <= k + 16'd1;
                    if (k == 16'd7) begin
                        mesh_rst    <= 1'b0;
                        state       <= S_CFG;
                        k           <= 16'd0;
                        cfg_q_valid <= 1'b0;
                    end
                end

                // One configuration word per cycle, through a registered
                // read of the image.
                S_CFG: begin
                    cfg_q       <= cfgm[k];
                    cfg_q_valid <= (k < NCFG);
                    cfg_we      <= cfg_q_valid;
                    cfg_cell    <= cfg_q[55:48];
                    cfg_addr    <= cfg_q[44:32];
                    cfg_wdata   <= cfg_q[31:0];
                    k <= k + 16'd1;
                    if (k == NCFG + 2) begin
                        cfg_we <= 1'b0;
                        state  <= S_RUN;
                    end
                end

                S_RUN: begin
                    cycles <= cycles + 1;
                    for (n = 0; n < P; n = n + 1)
                        if (hin_valid[n] && hin_ready[n]) iptr[n] <= iptr[n] + 16'd1;
                    for (m = 0; m < P; m = m + 1)
                        if (row_ok[m]) got[m*64 + hout_task[4*(m*P) +: 2]*16 + hout_index[4*(m*P) +: 4]] <= 1'b1;
                    outputs <= outputs + popcount(hout_valid);
                    errors  <= errors + popcount(row_bad) + popcount(stray);
                    links   <= links + popcount(link_xfer);
                    macs    <= macs + popcount(ev_mac);
                    if (|hout_valid) last_out <= cycles + 1;
                    if (outputs == NEXP || cycles == TIMEOUT) state <= S_END;
                end

                S_END: begin
                    runs <= runs + 32'd1;
                    if (errors != 0 || outputs != NEXP || links != `LINK_FLITS || macs != `MACS)
                        fails <= fails + 32'd1;
                    last_cycles  <= last_out;
                    last_outputs <= outputs;
                    last_errors  <= errors;
                    last_links   <= links;
                    last_macs    <= macs;
                    state <= S_RESET;
                    k     <= 16'd0;
                end
            endcase
        end
    end
endmodule
`endif
