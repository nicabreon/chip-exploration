// SPDX-License-Identifier: Apache-2.0
// A W x H mesh of cells (stage 3; cell v0.2 since stage 5). Cell (x, y) has index y*W + x.
// The host injects tokens into the north ports of the top row (hin_*[x]
// feeds cell (x, 0)). The other links at the edge are tied off: nothing
// enters, and nothing may leave (ready low), so a misrouted flit stalls
// instead of vanishing.
//
// link_xfer[4*c + d] pulses when cell c sends a flit to its neighbour in
// direction d (0 east, 1 west, 2 south, 3 north). For the kernel: stopped
// (budget spent) and ev_deny (a token of another region dropped) per cell;
// busy and scrubbing for the whole mesh.
module cell_mesh #(
    parameter W = 4,
    parameter H = 4,
    parameter FW = 51
) (
    input  wire              clk,
    input  wire              rst,
    input  wire              cfg_we,
    input  wire [7:0]        cfg_cell,
    input  wire [12:0]       cfg_addr,
    input  wire [31:0]       cfg_wdata,
    input  wire [W-1:0]      hin_valid,
    input  wire [W*FW-1:0]   hin_flit,
    output wire [W-1:0]      hin_ready,
    output wire [W*H-1:0]    hout_valid,
    output wire [W*H*4-1:0]  hout_task,
    output wire [W*H*4-1:0]  hout_index,
    output wire [W*H*32-1:0] hout_data,
    output wire [W*H*4-1:0]  link_xfer,
    output wire [W*H-1:0]    ev_mac,
    output wire [W*H-1:0]    ev_add,
    output wire [W*H-1:0]    ev_sram,
    output wire [W*H-1:0]    ev_deny,
    output wire [W*H-1:0]    stopped,
    output wire              busy,
    output wire              scrubbing
);
    localparam NC = W * H;
    wire [4*NC-1:0]    ov, or_, iv, ir;
    wire [4*NC*FW-1:0] of, ifl;
    wire [NC-1:0]      cbusy, cscrub;
    assign busy      = |cbusy;
    assign scrubbing = |cscrub;

    genvar x, y;
    generate
        for (y = 0; y < H; y = y + 1) begin : row
            for (x = 0; x < W; x = x + 1) begin : col
                localparam C = y * W + x;
                // east input <- east neighbour's west output, and so on.
                if (x < W - 1) begin : e
                    assign iv[4*C+0] = ov[4*(C+1)+1];
                    assign ifl[(4*C+0)*FW +: FW] = of[(4*(C+1)+1)*FW +: FW];
                    assign or_[4*C+0] = ir[4*(C+1)+1];
                end else begin : e_edge
                    assign iv[4*C+0] = 1'b0;
                    assign ifl[(4*C+0)*FW +: FW] = {FW{1'b0}};
                    assign or_[4*C+0] = 1'b0;
                end
                if (x > 0) begin : w
                    assign iv[4*C+1] = ov[4*(C-1)+0];
                    assign ifl[(4*C+1)*FW +: FW] = of[(4*(C-1)+0)*FW +: FW];
                    assign or_[4*C+1] = ir[4*(C-1)+0];
                end else begin : w_edge
                    assign iv[4*C+1] = 1'b0;
                    assign ifl[(4*C+1)*FW +: FW] = {FW{1'b0}};
                    assign or_[4*C+1] = 1'b0;
                end
                if (y < H - 1) begin : s
                    assign iv[4*C+2] = ov[4*(C+W)+3];
                    assign ifl[(4*C+2)*FW +: FW] = of[(4*(C+W)+3)*FW +: FW];
                    assign or_[4*C+2] = ir[4*(C+W)+3];
                end else begin : s_edge
                    assign iv[4*C+2] = 1'b0;
                    assign ifl[(4*C+2)*FW +: FW] = {FW{1'b0}};
                    assign or_[4*C+2] = 1'b0;
                end
                if (y > 0) begin : n
                    assign iv[4*C+3] = ov[4*(C-W)+2];
                    assign ifl[(4*C+3)*FW +: FW] = of[(4*(C-W)+2)*FW +: FW];
                    assign or_[4*C+3] = ir[4*(C-W)+2];
                end else begin : n_host
                    assign iv[4*C+3] = hin_valid[x];
                    assign ifl[(4*C+3)*FW +: FW] = hin_flit[x*FW +: FW];
                    assign hin_ready[x] = ir[4*C+3];
                    assign or_[4*C+3] = 1'b0;
                end

                cell_top #(.MY_X(x), .MY_Y(y), .FW(FW)) u (
                    .clk(clk), .rst(rst),
                    .nin_valid(iv[4*C +: 4]), .nin_flit(ifl[4*C*FW +: 4*FW]),
                    .nin_ready(ir[4*C +: 4]),
                    .nout_valid(ov[4*C +: 4]), .nout_flit(of[4*C*FW +: 4*FW]),
                    .nout_ready(or_[4*C +: 4]),
                    .hout_valid(hout_valid[C]), .hout_task(hout_task[4*C +: 4]),
                    .hout_index(hout_index[4*C +: 4]), .hout_data(hout_data[32*C +: 32]),
                    .cfg_we(cfg_we & (cfg_cell == C)), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
                    .stopped(stopped[C]), .scrubbing(cscrub[C]), .busy(cbusy[C]),
                    .ev_mac(ev_mac[C]), .ev_add(ev_add[C]), .ev_sram(ev_sram[C]),
                    .ev_deny(ev_deny[C])
                );
                assign link_xfer[4*C +: 4] = ov[4*C +: 4] & or_[4*C +: 4];
            end
        end
    endgenerate
endmodule
