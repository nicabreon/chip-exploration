// SPDX-License-Identifier: Apache-2.0
// One cell (cell v0.2): router, task engine and a 16 KiB SRAM of 1024 lines
// x 128 bits.
//
// Neighbour ports are packed in the order east, west, south, north. The
// host feeds the mesh through the north ports of the top row, so its tokens
// never share a queue with the results a cell sends.
//
// Configuration (cfg_*, written only by the kernel):
//   cfg_addr[12] = 1     SRAM word cfg_addr[11:0] (word w of line w/4 holds
//                        bytes 4*(w%4) .. 4*(w%4)+3)
//   0x000 .. 0x01f       task words (cell_engine.v)
//   0x020                region tag
//   0x021                budget
//   0x022                scrub: for 1024 cycles the engine is held in reset
//                        (tasks, accumulators, tag and budget cleared) while
//                        the SRAM is zeroed one line per cycle. The router
//                        keeps running: other regions' flits pass through.
module cell_top #(
    parameter MY_X = 0,
    parameter MY_Y = 0,
    parameter FW = 51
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
    output wire            stopped,
    output reg             scrubbing,
    output wire            busy,
    output wire            ev_mac,
    output wire            ev_add,
    output wire            ev_sram,
    output wire            ev_deny
);
    wire          tin_valid, tin_ready, tout_valid, tout_ready;
    wire [FW-1:0] tin_flit, tout_flit;
    wire [9:0]    sram_raddr;
    wire [127:0]  sram_rdata;
    wire [3:0]    own;
    wire          router_busy, engine_busy;

    wire scrub_cmd = cfg_we & ~cfg_addr[12] & (cfg_addr[11:0] == 12'h022);
    reg [9:0] zline;
    always @(posedge clk) begin
        if (rst) begin
            scrubbing <= 1'b0;
        end else if (scrub_cmd) begin
            scrubbing <= 1'b1;
            zline     <= 10'd0;
        end else if (scrubbing) begin
            zline <= zline + 10'd1;
            if (zline == 10'd1023) scrubbing <= 1'b0;
        end
    end
    assign busy = router_busy | engine_busy | scrubbing;

    cell_router #(.MY_X(MY_X), .MY_Y(MY_Y), .FW(FW)) router (
        .clk(clk), .rst(rst), .own(own),
        .in_valid({nin_valid, tout_valid}),
        .in_flit({nin_flit, tout_flit}),
        .in_ready({nin_ready, tout_ready}),
        .out_valid({nout_valid, tin_valid}),
        .out_flit({nout_flit, tin_flit}),
        .out_ready({nout_ready, tin_ready}),
        .busy(router_busy)
    );

    cell_engine #(.FW(FW)) engine (
        .clk(clk), .rst(rst | scrubbing),
        .tin_valid(tin_valid), .tin_flit(tin_flit), .tin_ready(tin_ready),
        .tout_valid(tout_valid), .tout_flit(tout_flit), .tout_ready(tout_ready),
        .hout_valid(hout_valid), .hout_task(hout_task), .hout_index(hout_index),
        .hout_data(hout_data),
        .cfg_we(cfg_we & ~cfg_addr[12] & ~scrub_cmd), .cfg_addr(cfg_addr[5:0]),
        .cfg_wdata(cfg_wdata),
        .sram_re(ev_sram), .sram_raddr(sram_raddr), .sram_rdata(sram_rdata),
        .own(own), .stopped(stopped), .busy(engine_busy),
        .ev_mac(ev_mac), .ev_add(ev_add), .ev_deny(ev_deny)
    );

    cell_sram sram (
        .clk(clk),
        .re(ev_sram), .raddr(sram_raddr), .rdata(sram_rdata),
        .we(cfg_we & cfg_addr[12]), .waddr(cfg_addr[11:0]), .wdata(cfg_wdata),
        .zero(scrubbing), .zline(zline)
    );
endmodule

// 16 KiB SRAM, 1024 lines x 128 bits: synchronous 128-bit read port and a
// 32-bit write port for loading, which the scrub uses to zero a whole line
// per cycle. Four 32-bit-wide banks, so FPGA tools map it to block RAM. For
// the ASAP7 energy measurement it is left out of synthesis and its reads
// are charged with the CACTI numbers.
module cell_sram (
    input  wire         clk,
    input  wire         re,
    input  wire [9:0]   raddr,
    output reg  [127:0] rdata,
    input  wire         we,
    input  wire [11:0]  waddr,
    input  wire [31:0]  wdata,
    input  wire         zero,
    input  wire [9:0]   zline
);
    reg [31:0] b0 [0:1023];
    reg [31:0] b1 [0:1023];
    reg [31:0] b2 [0:1023];
    reg [31:0] b3 [0:1023];
    wire [9:0]  wl = zero ? zline : waddr[11:2];
    wire [31:0] wd = zero ? 32'd0 : wdata;
    wire [3:0]  wb = zero ? 4'b1111 : {4{we}} & (4'b0001 << waddr[1:0]);
    always @(posedge clk) begin
        if (wb[0]) b0[wl] <= wd;
        if (wb[1]) b1[wl] <= wd;
        if (wb[2]) b2[wl] <= wd;
        if (wb[3]) b3[wl] <= wd;
        if (re) rdata <= {b3[raddr], b2[raddr], b1[raddr], b0[raddr]};
    end
endmodule
