// SPDX-License-Identifier: Apache-2.0
// Timing-only top for the FPGA (tools/fpga-fmax.sh): the systems of
// docs/structured-memory.md as tb/tb_rv32_dram.v builds them, minus the DRAM:
// the RV32I core (rtl/ref/rv32_core.v, unchanged), the data cache
// (rtl/ref/dcache.v), the walker (rtl/ref/walker.v) and the 64 KiB on-chip
// SRAM that holds code, stack and small data. The core's clock stops while
// the cache waits, here through a BUFGCE (the FPGA's glitch-free clock gate;
// the testbench uses a latch gate). The DRAM side is left as ports: the
// cache's and the walker's requests go out separately, lines come back on
// one shared return path. Vivado times it out of context, so only paths
// between registers count; ports are not constrained.
module mem_sys_fmax (
    input  wire         clk,
    input  wire         rst,
    // DRAM: requests of the cache (ids 0-15) and of the walker (ids 16-31)
    output wire         c_req,
    output wire         c_we,
    output wire [31:0]  c_addr,
    output wire [511:0] c_wdata,
    output wire [3:0]   c_id,
    output wire         w_req,
    output wire [31:0]  w_addr,
    output wire [4:0]   w_id,
    input  wire         m_rvalid,
    input  wire [4:0]   m_rid,
    input  wire [511:0] m_rdata,
    output wire         retire
);
    wire [31:0]  ia, da, dw, dr;
    wire         ie, de, hold;
    wire [3:0]   dwe;
    reg  [31:0]  ir, sr;
    wire         se;
    wire [31:0]  sa, sw, wrdata, s_rd;
    wire [3:0]   swe;
    wire         wwait;

    wire gclk;
    BUFGCE gate (.I(clk), .CE(~hold), .O(gclk));

    rv32_core core (
        .clk(gclk), .rst(rst),
        .imem_addr(ia), .imem_en(ie), .imem_rdata(ir),
        .dmem_addr(da), .dmem_en(de), .dmem_we(dwe), .dmem_wdata(dw), .dmem_rdata(dr),
        .retire(retire)
    );
    dcache dc (
        .clk(clk), .rst(rst),
        .c_en(de), .c_addr(da), .c_we(dwe), .c_wdata(dw), .c_rdata(dr), .c_hold(hold),
        .s_en(se), .s_addr(sa), .s_we(swe), .s_wdata(sw), .s_rdata(s_rd), .s_wait(wwait),
        .m_req(c_req), .m_we(c_we), .m_addr(c_addr), .m_wdata(c_wdata), .m_id(c_id),
        .m_rvalid(m_rvalid & ~m_rid[4]), .m_rid(m_rid[3:0]), .m_rdata(m_rdata)
    );
    wire w_sel = sa[31:16] == 16'h0002;
    walker wk (
        .clk(clk), .rst(rst),
        .mm_en(se & w_sel), .mm_we(swe != 4'b0), .mm_addr(sa[7:0]), .mm_wdata(sw),
        .mm_rdata(wrdata), .mm_wait(wwait),
        .d_req(w_req), .d_addr(w_addr), .d_id(w_id),
        .d_rvalid(m_rvalid), .d_rid(m_rid), .d_rdata(m_rdata)
    );
    reg rd_w = 1'b0;
    always @(posedge clk) if (se && swe == 4'b0) rd_w <= w_sel;
    assign s_rd = rd_w ? wrdata : sr;

    // the 64 KiB on-chip SRAM: instruction port on the core's clock, data
    // port (the cache's uncached path) on clk; block RAM on the FPGA
    (* ram_style = "block" *) reg [31:0] mem [0:16383];
    always @(posedge gclk) if (ie) ir <= mem[ia[15:2]];
    always @(posedge clk)
        if (se && sa[31:16] == 16'h0000) begin
            if (swe[0]) mem[sa[15:2]][7:0] <= sw[7:0];
            if (swe[1]) mem[sa[15:2]][15:8] <= sw[15:8];
            if (swe[2]) mem[sa[15:2]][23:16] <= sw[23:16];
            if (swe[3]) mem[sa[15:2]][31:24] <= sw[31:24];
            if (swe == 4'b0) sr <= mem[sa[15:2]];
        end
endmodule
