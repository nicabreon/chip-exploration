// SPDX-License-Identifier: Apache-2.0
// The walker of system S2 on a clock of its own (docs/structured-memory.md
// step 9). Everything that crosses goes through a queue between two clocks,
// as in a chip: its write pointer reaches the reading side through two
// flip-flops there, so an entry is seen two to three edges of the reading
// clock after it was written. The queue of DRAM requests can fill when the
// controller refuses: its read pointer comes back through two flip-flops as
// well, and `ready` is low while no entry is known to be free. The others hold
// no more than the walker has outstanding; overflow ends the run.
// Behavioural, part of the simulation.

// a queue written on one clock and read on another; valid/dout show the
// oldest entry, pop takes it
module cross_fifo #(
    parameter W = 8,
    parameter AW = 7                   // log2(entries)
) (
    input  wire         rst,
    input  wire         iclk,
    input  wire         push,
    output wire         ready,
    input  wire [W-1:0] din,
    input  wire         oclk,
    output wire         valid,
    output wire [W-1:0] dout,
    input  wire         pop
);
    reg [W-1:0] q [0:(1 << AW)-1];
    reg [AW:0]  wp = 0, rp = 0, wp1 = 0, wp2 = 0, rp1 = 0, rp2 = 0;
    wire [AW:0] held = wp - rp2;       // at most: some may have been read since
    assign ready = held < (1 << AW);
    always @(posedge iclk)
        if (rst) begin
            rp1 <= 0; rp2 <= 0;
        end else begin
            rp1 <= rp;
            rp2 <= rp1;
        end
    wire [AW:0] n = wp - rp;
    assign valid = rp != wp2;
    assign dout = q[rp[AW-1:0]];
    always @(posedge iclk)
        if (rst) wp <= 0;
        else if (push) begin
            q[wp[AW-1:0]] <= din;
            wp <= wp + 1'b1;
            if (n >= (1 << AW)) begin
                $display("cross_fifo: overflow");
                $finish;
            end
        end
    always @(posedge oclk)
        if (rst) begin
            rp <= 0; wp1 <= 0; wp2 <= 0;
        end else begin
            wp1 <= wp;
            wp2 <= wp1;
            if (pop && valid) rp <= rp + 1'b1;
        end
endmodule

module wk_bridge #(
    parameter IDW = 6
) (
    input  wire           rst,
    // the core's and the controller's clock
    input  wire           clk,
    input  wire           c_en,        // the registers, as the walker has them
    input  wire           c_we,
    input  wire [7:0]     c_addr,
    input  wire [31:0]    c_wdata,
    output wire [31:0]    c_rdata,
    output wire           c_wait,
    output wire           m_req,       // DRAM, as the walker (or its cache) has it
    input  wire           m_ready,
    input  wire           m_posted,
    output wire           m_we,
    output wire           m_nc,
    output wire [31:0]    m_addr,
    output wire [511:0]   m_wdata,
    output wire [15:0]    m_wmask,
    output wire [IDW-1:0] m_id,
    input  wire           m_rvalid,
    input  wire [IDW-1:0] m_rid,
    input  wire [511:0]   m_rdata,
    // the walker's clock
    input  wire           wclk,
    output wire           w_en,
    output wire           w_we,
    output wire [7:0]     w_addr,
    output wire [31:0]    w_wdata,
    input  wire [31:0]    w_rdata,
    input  wire           w_wait,
    input  wire           d_req,
    output wire           d_ready,
    output wire           d_posted,
    input  wire           d_we,
    input  wire           d_nc,
    input  wire [31:0]    d_addr,
    input  wire [511:0]   d_wdata,
    input  wire [15:0]    d_wmask,
    input  wire [IDW-1:0] d_id,
    output wire           d_rvalid,
    output wire [IDW-1:0] d_rid,
    output wire [511:0]   d_rdata
);
    // register accesses, in the core's order; one read at a time is open
    wire cmd_v, cmd_we;
    reg  w_rd = 1'b0;                  // a read's answer is awaited
    wire w_ans = w_rd && !w_wait;
    assign w_en = cmd_v && (!w_rd || !w_wait);
    assign w_we = cmd_we;
    cross_fifo #(.W(41)) cmd (.rst(rst),
        .iclk(clk), .push(c_en), .ready(), .din({c_we, c_addr, c_wdata}),
        .oclk(wclk), .valid(cmd_v), .dout({cmd_we, w_addr, w_wdata}), .pop(w_en));
    always @(posedge wclk)
        if (rst) w_rd <= 1'b0;
        else if (w_en && !w_we) w_rd <= 1'b1;
        else if (w_ans) w_rd <= 1'b0;
    // answers
    reg  c_rd = 1'b0;
    wire ans_v;
    assign c_wait = c_rd && !ans_v;
    cross_fifo #(.W(32)) ans (.rst(rst),
        .iclk(wclk), .push(w_ans), .ready(), .din(w_rdata),
        .oclk(clk), .valid(ans_v), .dout(c_rdata), .pop(c_rd));
    always @(posedge clk)
        if (rst) c_rd <= 1'b0;
        else if (c_en && !c_we) c_rd <= 1'b1;
        else if (ans_v) c_rd <= 1'b0;
    // requests to DRAM and its answers
    cross_fifo #(.W(2 + 32 + 512 + 16 + IDW), .AW(4)) rq (.rst(rst),
        .iclk(wclk), .push(d_req & d_ready), .ready(d_ready),
        .din({d_we, d_nc, d_addr, d_wdata, d_wmask, d_id}),
        .oclk(clk), .valid(m_req), .dout({m_we, m_nc, m_addr, m_wdata, m_wmask, m_id}),
        .pop(m_ready));
    // lines of results the controller has taken
    cross_fifo #(.W(1)) po (.rst(rst),
        .iclk(clk), .push(m_posted), .ready(), .din(1'b1),
        .oclk(wclk), .valid(d_posted), .dout(), .pop(1'b1));
    cross_fifo #(.W(IDW + 512)) rs (.rst(rst),
        .iclk(clk), .push(m_rvalid), .ready(), .din({m_rid, m_rdata}),
        .oclk(wclk), .valid(d_rvalid), .dout({d_rid, d_rdata}), .pop(1'b1));
endmodule
