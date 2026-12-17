// SPDX-License-Identifier: Apache-2.0
// Runs an image from `lautan-sim rtl-layer` on cell_mesh and checks it
// against the simulator: every output value, and the number of link
// crossings. Needs params.vh, cfg.hex, inject.hex and expect.hex from the
// image directory (include path and working directory).
`timescale 1ns / 1ps
`include "params.vh"
module tb;
    localparam P = `P, NC = P * P, FW = 51;
    reg clk = 1'b0, rst = 1'b1;
    always #0.5 clk = ~clk;

    reg              cfg_we = 1'b0;
    reg  [7:0]       cfg_cell = 8'd0;
    reg  [12:0]      cfg_addr = 13'd0;
    reg  [31:0]      cfg_wdata = 32'd0;
    reg  [P-1:0]     hin_valid = {P{1'b0}};
    reg  [P*FW-1:0]  hin_flit = {P*FW{1'b0}};
    wire [P-1:0]     hin_ready;
    wire [NC-1:0]    hout_valid, ev_mac, ev_add, ev_sram;
    wire [NC*4-1:0]  hout_task, hout_index, link_xfer;
    wire [NC*32-1:0] hout_data;

    cell_mesh #(.W(P), .H(P), .FW(FW)) dut (
        .clk(clk), .rst(rst),
        .cfg_we(cfg_we), .cfg_cell(cfg_cell), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .hin_valid(hin_valid), .hin_flit(hin_flit), .hin_ready(hin_ready),
        .hout_valid(hout_valid), .hout_task(hout_task), .hout_index(hout_index),
        .hout_data(hout_data), .link_xfer(link_xfer),
        .ev_mac(ev_mac), .ev_add(ev_add), .ev_sram(ev_sram)
    );

    reg [63:0] cfgm [0:`NCFG-1];
    reg [63:0] injm [0:`NINJ-1];
    reg [63:0] expm [0:`NEXP-1];
    reg [31:0] exp_val [0:NC*256-1];
    reg        exp_has [0:NC*256-1];
    reg        got     [0:NC*256-1];
    integer    ifirst [0:P-1];
    integer    ilast  [0:P-1];
    integer    iptr   [0:P-1];

    integer h, i, c, key, received, errors, cycles, last_out, links, macs, adds, reads;
    reg running;

    initial begin
        $readmemh("cfg.hex", cfgm);
        $readmemh("inject.hex", injm);
        $readmemh("expect.hex", expm);
        for (i = 0; i < NC * 256; i = i + 1) begin
            exp_has[i] = 1'b0;
            got[i] = 1'b0;
        end
        for (i = 0; i < `NEXP; i = i + 1) begin
            key = expm[i][63:48] * 256 + expm[i][47:40] * 16 + expm[i][39:32];
            exp_val[key] = expm[i][31:0];
            exp_has[key] = 1'b1;
        end
        for (h = 0; h < P; h = h + 1) begin
            ifirst[h] = 0;
            ilast[h] = 0;
        end
        for (i = `NINJ - 1; i >= 0; i = i - 1) ifirst[injm[i][63:52]] = i;
        for (i = 0; i < `NINJ; i = i + 1) ilast[injm[i][63:52]] = i + 1;
        for (h = 0; h < P; h = h + 1) iptr[h] = ifirst[h];

        received = 0; errors = 0; cycles = 0; last_out = 0;
        links = 0; macs = 0; adds = 0; reads = 0; running = 1'b0;

        // Reset, then configure (a task exists once written after reset).
        repeat (2) @(negedge clk);
        rst = 1'b0;
        for (i = 0; i < `NCFG; i = i + 1) begin
            @(negedge clk);
            cfg_we    = 1'b1;
            cfg_cell  = cfgm[i][63:48];
            cfg_addr  = cfgm[i][44:32];
            cfg_wdata = cfgm[i][31:0];
        end
        @(negedge clk);
        cfg_we = 1'b0;
        @(negedge clk);
        running = 1'b1;
`ifdef VCD
        $dumpfile(`VCD);
        $dumpvars(0, dut);
`endif
    end

    // Host injection into the top row, column h: its flits in order, one
    // per cycle when the cell takes them.
    always @(posedge clk) begin
        if (running) begin
            for (h = 0; h < P; h = h + 1) begin
                if (hin_valid[h] && hin_ready[h]) iptr[h] = iptr[h] + 1;
                if (iptr[h] < ilast[h]) begin
                    hin_valid[h] <= 1'b1;
                    hin_flit[h*FW +: FW] <= injm[iptr[h]][FW-1:0];
                end else begin
                    hin_valid[h] <= 1'b0;
                end
            end
        end
    end

    // Count, check outputs, stop.
    always @(posedge clk) begin
        if (running) begin
            cycles = cycles + 1;
            for (c = 0; c < NC; c = c + 1) begin
                for (i = 0; i < 4; i = i + 1) links = links + link_xfer[4*c + i];
                macs  = macs + ev_mac[c];
                adds  = adds + ev_add[c];
                reads = reads + ev_sram[c];
                if (hout_valid[c]) begin
                    key = c * 256 + hout_task[4*c +: 4] * 16 + hout_index[4*c +: 4];
                    last_out = cycles;
                    if (!exp_has[key] || got[key]) begin
                        $display("unexpected output: cell %0d task %0d index %0d", c,
                                 hout_task[4*c +: 4], hout_index[4*c +: 4]);
                        errors = errors + 1;
                    end else if (exp_val[key] !== hout_data[32*c +: 32]) begin
                        $display("wrong output: cell %0d task %0d index %0d: %0d, expected %0d", c,
                                 hout_task[4*c +: 4], hout_index[4*c +: 4],
                                 $signed(hout_data[32*c +: 32]), $signed(exp_val[key]));
                        errors = errors + 1;
                    end
                    got[key] = 1'b1;
                    received = received + 1;
                end
            end
            if (received == `NEXP || cycles > 1000000) begin
                if (received != `NEXP) begin
                    $display("timeout: %0d of %0d outputs", received, `NEXP);
                    errors = errors + 1;
                end
                if (links != `LINK_FLITS) begin
                    $display("link crossings %0d, simulator counts %0d", links, `LINK_FLITS);
                    errors = errors + 1;
                end
                if (macs != `MACS) begin
                    $display("MACs %0d, expected %0d", macs, `MACS);
                    errors = errors + 1;
                end
                $display("RESULT %s cycles=%0d sim_cycles=%0d outputs=%0d links=%0d macs=%0d adds=%0d sram_reads=%0d",
                         errors == 0 ? "PASS" : "FAIL", last_out, `SIM_CYCLES, received, links,
                         macs, adds, reads);
                $finish;
            end
        end
    end
endmodule
