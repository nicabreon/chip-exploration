// One cell (stage 3, cell v0): router, task engine and a 16 KiB SRAM of
// 1024 lines x 128 bits.
//
// Neighbour ports are packed in the order east, west, south, north. The
// host feeds the mesh through the north ports of the top row, so its tokens
// never share a queue with the results a cell sends.
// Configuration: cfg_addr[12] = 1 writes 32-bit word cfg_addr[11:0] of the
// SRAM (word w of line w/4 holds bytes 4*(w%4) .. 4*(w%4)+3);
// cfg_addr[12] = 0 writes task word cfg_addr[4:0].
module cell_top #(
    parameter MY_X = 0,
    parameter MY_Y = 0,
    parameter FW = 47
) (
    input  wire            clk,
    input  wire            rst,
    input  wire [3:0]      nin_valid,
    input  wire [4*FW-1:0] nin_flit,
    output wire [3:0]      nin_ready,
    output wire [3:0]      nout_valid,
    output wire [4*FW-1:0] nout_flit,
    input  wire [3:0]      nout_ready,
    output wire            hout_valid,
    output wire [3:0]      hout_task,
    output wire [3:0]      hout_index,
    output wire [31:0]     hout_data,
    input  wire            cfg_we,
    input  wire [12:0]     cfg_addr,
    input  wire [31:0]     cfg_wdata,
    output wire            ev_mac,
    output wire            ev_add,
    output wire            ev_sram
);
    wire          tin_valid, tin_ready, tout_valid, tout_ready;
    wire [FW-1:0] tin_flit, tout_flit;
    wire [9:0]    sram_raddr;
    wire [127:0]  sram_rdata;

    cell_router #(.MY_X(MY_X), .MY_Y(MY_Y), .FW(FW)) router (
        .clk(clk), .rst(rst),
        .in_valid({nin_valid, tout_valid}),
        .in_flit({nin_flit, tout_flit}),
        .in_ready({nin_ready, tout_ready}),
        .out_valid({nout_valid, tin_valid}),
        .out_flit({nout_flit, tin_flit}),
        .out_ready({nout_ready, tin_ready})
    );

    cell_engine #(.FW(FW)) engine (
        .clk(clk), .rst(rst),
        .tin_valid(tin_valid), .tin_flit(tin_flit), .tin_ready(tin_ready),
        .tout_valid(tout_valid), .tout_flit(tout_flit), .tout_ready(tout_ready),
        .hout_valid(hout_valid), .hout_task(hout_task), .hout_index(hout_index),
        .hout_data(hout_data),
        .cfg_we(cfg_we & ~cfg_addr[12]), .cfg_addr(cfg_addr[4:0]), .cfg_wdata(cfg_wdata),
        .sram_re(ev_sram), .sram_raddr(sram_raddr), .sram_rdata(sram_rdata),
        .ev_mac(ev_mac), .ev_add(ev_add)
    );

    cell_sram sram (
        .clk(clk),
        .re(ev_sram), .raddr(sram_raddr), .rdata(sram_rdata),
        .we(cfg_we & cfg_addr[12]), .waddr(cfg_addr[11:0]), .wdata(cfg_wdata)
    );
endmodule

// 16 KiB SRAM, 1024 lines x 128 bits: synchronous 128-bit read port and a
// 32-bit write port for loading. Four 32-bit-wide banks, so FPGA tools map
// it to block RAM. For the ASAP7 energy measurement it is left out of
// synthesis and its reads are charged with the CACTI numbers.
module cell_sram (
    input  wire         clk,
    input  wire         re,
    input  wire [9:0]   raddr,
    output reg  [127:0] rdata,
    input  wire         we,
    input  wire [11:0]  waddr,
    input  wire [31:0]  wdata
);
    reg [31:0] b0 [0:1023];
    reg [31:0] b1 [0:1023];
    reg [31:0] b2 [0:1023];
    reg [31:0] b3 [0:1023];
    always @(posedge clk) begin
        if (we && waddr[1:0] == 2'd0) b0[waddr[11:2]] <= wdata;
        if (we && waddr[1:0] == 2'd1) b1[waddr[11:2]] <= wdata;
        if (we && waddr[1:0] == 2'd2) b2[waddr[11:2]] <= wdata;
        if (we && waddr[1:0] == 2'd3) b3[waddr[11:2]] <= wdata;
        if (re) rdata <= {b3[raddr], b2[raddr], b1[raddr], b0[raddr]};
    end
endmodule
