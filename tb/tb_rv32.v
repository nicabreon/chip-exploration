// SPDX-License-Identifier: Apache-2.0
// Testbench for the reference RV32I core (rtl/ref/rv32_core.v): one 64 KiB
// memory loaded from PROG (32-bit hex words) behind two synchronous ports.
// The run ends when the program stores its checksum to 0x10000.
// Prints: cycles instret ireads dreads dwrites checksum.
`timescale 1ns / 1ps
`ifndef PROG
`define PROG "target/bench/sort.hex"
`endif
`ifndef MAXCYC
`define MAXCYC 2000000
`endif
module tb_rv32;
    reg clk = 0, rst = 1;
    always #5 clk = ~clk;

    wire [31:0] ia, da, dw;
    wire        ie, de, ret;
    wire [3:0]  dwe;
    reg  [31:0] ir, dr;
    reg  [31:0] mem [0:16383];

    rv32_core dut (
        .clk(clk), .rst(rst),
        .imem_addr(ia), .imem_en(ie), .imem_rdata(ir),
        .dmem_addr(da), .dmem_en(de), .dmem_we(dwe), .dmem_wdata(dw), .dmem_rdata(dr),
        .retire(ret)
    );

    integer i, cycles = 0, instret = 0, ireads = 0, dreads = 0, dwrites = 0;
    reg done = 0;
    reg [31:0] sum;
    initial begin
        for (i = 0; i < 16384; i = i + 1) mem[i] = 32'd0;
        $readmemh(`PROG, mem);
`ifdef VCD
        $dumpfile(`VCD);
        $dumpvars(0, dut);
`endif
        repeat (3) @(posedge clk);
        rst <= 0;
    end

    always @(posedge clk) begin
        if (ie) ir <= mem[ia[15:2]];
        if (de) begin
            if (dwe != 4'b0) begin
                if (da == 32'h00010000) begin
                    done <= 1;
                    sum <= dw;
                end else if (da < 32'h00010000) begin
                    if (dwe[0]) mem[da[15:2]][7:0] <= dw[7:0];
                    if (dwe[1]) mem[da[15:2]][15:8] <= dw[15:8];
                    if (dwe[2]) mem[da[15:2]][23:16] <= dw[23:16];
                    if (dwe[3]) mem[da[15:2]][31:24] <= dw[31:24];
                end
            end else
                dr <= mem[da[15:2]];
        end
        if (!rst) begin
            cycles <= cycles + 1;
            instret <= instret + ret;
            ireads <= ireads + ie;
            dreads <= dreads + (de & (dwe == 4'b0));
            dwrites <= dwrites + (de & (dwe != 4'b0));
        end
        if (done) begin
            $display("cycles %0d instret %0d ireads %0d dreads %0d dwrites %0d checksum %08x",
                     cycles, instret, ireads, dreads, dwrites, sum);
            $finish;
        end
        if (cycles > `MAXCYC) begin
            $display("TIMEOUT cycles %0d instret %0d pc %08x", cycles, instret, ia);
            $finish;
        end
    end
endmodule
