// SPDX-License-Identifier: Apache-2.0
// Testbench for the scalar dataflow cell (rtl/cell/df_pe.v): one cell runs a
// loop graph whose tokens come back to itself, N iterations of
//   i1 = i + z (z = 1, made from s so the counter waits for the
//   iteration's sum and no port gets a second token); c = i1 < N; x = xorshift(x); mem[0x100 + 4*i1] = x;
//   s = s + (x & 255); steer i1, x, s around the loop while c,
// 20 node firings an iteration: 11 ALU, 4 copies (fan-out), 3 steers,
// 1 store, 1 ordering node. Results leave as tokens to cell 0xff.
// Prints: cycles firings stores checksum errors.
`timescale 1ns / 1ps
`ifndef ITERS
`define ITERS 200
`endif
module tb_df_pe;
    reg clk = 0, rst = 1;
    always #5 clk = ~clk;

    reg         cfg_we = 0;
    reg  [4:0]  cfg_addr;
    reg  [55:0] cfg_data;
    reg         inj = 0;
    reg  [4:0]  inj_task;
    reg         inj_port;
    reg  [31:0] inj_data;
    wire        ov, fire, me, mw;
    wire [13:0] od;
    wire [31:0] odata, ma, mwd;
    reg  [31:0] mrd;
    reg  [31:0] mem [0:1023];

    // tokens to this cell (0) come back the next cycle; injection otherwise
    wire back = ov & (od[13:6] == 8'h00);
    wire        iv = back | inj;
    wire [4:0]  it = back ? od[5:1] : inj_task;
    wire        ip = back ? od[0] : inj_port;
    wire [31:0] id = back ? odata : inj_data;

    df_pe dut (
        .clk(clk), .rst(rst), .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_data(cfg_data),
        .in_valid(iv), .in_task(it), .in_port(ip), .in_data(id),
        .out_valid(ov), .out_dst(od), .out_data(odata), .out_ready(1'b1),
        .mem_en(me), .mem_we(mw), .mem_addr(ma), .mem_wdata(mwd), .mem_rdata(mrd), .fire(fire)
    );

    always @(posedge clk) if (me) begin
        if (mw) mem[ma[11:2]] <= mwd;
        else mrd <= mem[ma[11:2]];
    end

    // entry: kind fn two ie imm nd dst1 dst0
    function [55:0] ent(input [2:0] k, input [3:0] f, input tw, input ie, input [15:0] im,
                        input [1:0] n, input [13:0] a1, input [13:0] a0);
        ent = {k, f, tw, ie, im, n, a1, a0, 1'b0};
    endfunction
    function [13:0] D(input [7:0] c, input [4:0] t, input p);
        D = {c, t, p};
    endfunction
    localparam [2:0] ALU = 0, STEER = 1, LD = 2, ST = 3;
    localparam [3:0] ADD = 0, SLL = 2, SLT = 3, XOR = 5, SRL = 6, AND = 9, GEU = 13;
    localparam [7:0] ME = 8'h00, EX = 8'hff;

    task cfg(input [4:0] a, input [55:0] d);
        begin
            @(negedge clk);
            cfg_we = 1;
            cfg_addr = a;
            cfg_data = d;
            @(negedge clk);
            cfg_we = 0;
        end
    endtask
    task put(input [4:0] t, input p, input [31:0] d);
        begin
            @(negedge clk);
            while (back) @(negedge clk);
            inj = 1;
            inj_task = t;
            inj_port = p;
            inj_data = d;
            @(negedge clk);
            inj = 0;
        end
    endtask

    integer i, cycles = 0, firings = 0, stores = 0, errors = 0, got = 0;
    reg [31:0] ex_i, ex_x, ex_s, wx, ws, wsum;
    reg counting = 0;
`ifdef TRACE
    always @(posedge clk) begin
        if (iv) $display("%0t in  t%0d.p%0d = %0d", $time, it, ip, id);
        if (ov) $display("%0t out d%0h = %0d", $time, od, odata);
        if (fire) $display("%0t fire", $time);
    end
`endif
    always @(posedge clk) begin
        if (counting) begin
            cycles <= cycles + 1;
            firings <= firings + fire;
            stores <= stores + (me & mw);
        end
        if (!rst && ov === 1'b1 && od[13:6] == EX) begin
            case (od[5:1])
                5'd0: ex_i <= odata;
                5'd1: ex_x <= odata;
                default: ex_s <= odata;
            endcase
            got <= got + 1;
        end
    end

    initial begin
`ifdef VCD
        $dumpfile(`VCD);
        $dumpvars(0, dut);
`endif
        for (i = 0; i < 1024; i = i + 1) mem[i] = 0;
        repeat (3) @(posedge clk);
        rst = 0;
        cfg(0,  ent(ALU, ADD, 1, 0, 0, 2, D(ME, 17, 0), D(ME, 1, 0)));     // i1 = i + z
        cfg(1,  ent(ALU, SLT, 0, 1, `ITERS, 2, D(ME, 15, 0), D(ME, 3, 1)));// c = i1 < N
        cfg(15, ent(ALU, ADD, 0, 1, 0, 2, D(ME, 14, 1), D(ME, 12, 1)));    // copy c
        cfg(17, ent(ALU, ADD, 0, 1, 0, 2, D(ME, 16, 0), D(ME, 3, 0)));     // copy i1
        cfg(3,  ent(STEER, 0, 1, 0, 0, 2, D(EX, 0, 0), D(ME, 0, 0)));      // steer i1
        cfg(16, ent(ALU, SLL, 0, 1, 2, 1, 0, D(ME, 19, 0)));               // addr = i1 << 2
        cfg(13, ent(ALU, ADD, 0, 1, 0, 2, D(ME, 5, 0), D(ME, 4, 0)));      // copy x
        cfg(4,  ent(ALU, SLL, 0, 1, 13, 1, 0, D(ME, 5, 1)));
        cfg(5,  ent(ALU, XOR, 1, 0, 0, 2, D(ME, 7, 0), D(ME, 6, 0)));
        cfg(6,  ent(ALU, SRL, 0, 1, 17, 1, 0, D(ME, 7, 1)));
        cfg(7,  ent(ALU, XOR, 1, 0, 0, 2, D(ME, 9, 0), D(ME, 8, 0)));
        cfg(8,  ent(ALU, SLL, 0, 1, 5, 1, 0, D(ME, 9, 1)));
        cfg(9,  ent(ALU, XOR, 1, 0, 0, 2, D(ME, 18, 0), D(ME, 12, 0)));    // x6
        cfg(18, ent(ALU, ADD, 0, 1, 0, 2, D(ME, 19, 1), D(ME, 10, 0)));    // copy x6
        cfg(19, ent(ST, 0, 1, 0, 16'h0100, 0, 0, 0));                      // mem[addr+0x100] = x6
        cfg(10, ent(ALU, AND, 0, 1, 255, 1, 0, D(ME, 11, 1)));             // m = x6 & 255
        cfg(11, ent(ALU, ADD, 1, 0, 0, 2, D(ME, 20, 0), D(ME, 14, 0)));    // s1 = s + m
        cfg(20, ent(ALU, GEU, 0, 1, 0, 1, 0, D(ME, 0, 1)));                // z = (s1 >= 0) = 1
        cfg(12, ent(STEER, 0, 1, 0, 0, 2, D(EX, 1, 0), D(ME, 13, 0)));     // steer x6
        cfg(14, ent(STEER, 0, 1, 0, 0, 2, D(EX, 2, 0), D(ME, 11, 0)));     // steer s1
        counting = 1;
        put(0, 1, 32'd1);           // z
        put(11, 0, 32'd0);          // s
        put(13, 0, 32'h12345678);   // x
        put(0, 0, 32'd0);           // i: starts the loop
        while (got < 3 && cycles < 100 * `ITERS) @(posedge clk);
        counting = 0;
        // expected
        wx = 32'h12345678;
        ws = 0;
        wsum = 0;
        for (i = 1; i <= `ITERS; i = i + 1) begin
            wx = wx ^ (wx << 13);
            wx = wx ^ (wx >> 17);
            wx = wx ^ (wx << 5);
            ws = ws + (wx & 255);
            if (mem[64 + i] !== wx) errors = errors + 1;
        end
        if (ex_i !== `ITERS) errors = errors + 1;
        if (ex_x !== wx) errors = errors + 1;
        if (ex_s !== ws) errors = errors + 1;
        $display("cycles %0d firings %0d stores %0d checksum %08x errors %0d",
                 cycles, firings, stores, ex_x ^ ex_s ^ ex_i, errors);
        $finish;
    end
endmodule
