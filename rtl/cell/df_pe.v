// SPDX-License-Identifier: Apache-2.0
// Scalar dataflow cell, stage 6 B (docs/pembanding.md): the "control cell"
// that executes decision code as a graph. Measured on ASAP7 to price one
// node firing; not yet joined to the router or the mesh.
//
// - T task slots, each a graph node: kind, ALU function, an optional 16-bit
//   immediate as second operand, up to two destinations {cell, task, port}.
// - Tokens {task, port, data} arrive one a cycle into an operand store; a
//   task whose operands are all present is queued (FIFO) and fires.
//   Static dataflow: the graph must not send a second token to a port
//   before the first one is consumed (no per-arc acknowledgement).
// - Firing: one a cycle; a second destination or a load costs one more.
// - Kinds: ALU (add sub sll slt sltu xor srl sra or and eq ne ge geu);
//   STEER (value on port 0 to destination 0 when port 1 is non-zero, else to
//   destination 1); LD and ST on the cell's SRAM port, address port 0 plus
//   the immediate, store data on port 1.
//
// Task entry (56 bits): [55:53] kind, [52:49] fn, [48] two operands,
// [47] immediate as operand B, [46:31] immediate, [30:29] destinations,
// [28:15] dst1, [14:1] dst0, [0] unused. A destination is
// {cell[7:0], task[4:0], port}.
module df_pe #(
    parameter T = 32
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        cfg_we,
    input  wire [4:0]  cfg_addr,
    input  wire [55:0] cfg_data,
    input  wire        in_valid,
    input  wire [4:0]  in_task,
    input  wire        in_port,
    input  wire [31:0] in_data,
    output reg         out_valid,
    output reg  [13:0] out_dst,
    output reg  [31:0] out_data,
    input  wire        out_ready,
    output wire        mem_en,
    output wire        mem_we,
    output wire [31:0] mem_addr,
    output wire [31:0] mem_wdata,
    input  wire [31:0] mem_rdata,
    output wire        fire
);
    localparam [2:0] K_ALU = 3'd0, K_STEER = 3'd1, K_LD = 3'd2, K_ST = 3'd3;

    reg [55:0] tab [0:T-1];
    reg [T-1:0] two;
    reg [31:0] op0 [0:T-1];
    reg [31:0] op1 [0:T-1];
    reg [T-1:0] p0, p1;

    always @(posedge clk) if (cfg_we) begin
        tab[cfg_addr] <= cfg_data;
        two[cfg_addr] <= cfg_data[48];
    end

    // ---------------------------------------------------------- arrival
    wire full = in_port ? p0[in_task] : (~two[in_task] | p1[in_task]);
    reg  [4:0] q [0:T-1];
    reg  [5:0] qh, qt;            // head, tail (one spare bit)
    wire       qne = qh != qt;
    wire       push = in_valid & full;
    always @(posedge clk) begin
        if (in_valid) begin
            if (in_port) op1[in_task] <= in_data;
            else op0[in_task] <= in_data;
        end
        if (rst) begin
            p0 <= {T{1'b0}};
            p1 <= {T{1'b0}};
        end else if (in_valid) begin
            if (full) begin
                p0[in_task] <= 1'b0;
                p1[in_task] <= 1'b0;
            end else if (in_port) p1[in_task] <= 1'b1;
            else p0[in_task] <= 1'b1;
        end
        if (push) q[qt[4:0]] <= in_task;
    end

    // ---------------------------------------------------------- firing
    reg         xv;
    reg  [1:0]  xph;
    reg  [55:0] xe;
    reg  [31:0] xa, xb;
    wire [2:0]  kind = xe[55:53];
    wire [3:0]  fn = xe[52:49];
    wire        ie = xe[47];
    wire [31:0] imm = {{16{xe[46]}}, xe[46:31]};
    wire [1:0]  nd = xe[30:29];
    wire [13:0] d1 = xe[28:15], d0 = xe[14:1];
    wire [31:0] b = ie ? imm : xb;
    wire [4:0]  sh = b[4:0];
    reg  [31:0] res;
    always @(*) begin
        case (fn)
            4'd0: res = xa + b;
            4'd1: res = xa - b;
            4'd2: res = xa << sh;
            4'd3: res = {31'd0, $signed(xa) < $signed(b)};
            4'd4: res = {31'd0, xa < b};
            4'd5: res = xa ^ b;
            4'd6: res = xa >> sh;
            4'd7: res = $signed(xa) >>> sh;
            4'd8: res = xa | b;
            4'd9: res = xa & b;
            4'd10: res = {31'd0, xa == b};
            4'd11: res = {31'd0, xa != b};
            4'd12: res = {31'd0, $signed(xa) >= $signed(b)};
            default: res = {31'd0, xa >= b};
        endcase
    end

    wire free = ~out_valid | out_ready;
    wire go = xv & free;
    // done: the task leaves the firing stage this cycle
    wire done = go & (kind == K_STEER || kind == K_ST ||
                      (kind == K_ALU && (xph == 2'd1 || nd != 2'd2)) ||
                      (kind == K_LD && ((xph == 2'd1 && nd != 2'd2) || xph == 2'd2)));
    wire pop = qne & (~xv | done);
    assign fire = pop;

    assign mem_en = go & (xph == 2'd0) & (kind == K_LD || kind == K_ST);
    assign mem_we = kind == K_ST;
    assign mem_addr = xa + imm;
    assign mem_wdata = xb;

    always @(posedge clk) begin
        if (rst) begin
            qh <= 6'd0;
            qt <= 6'd0;
            xv <= 1'b0;
            out_valid <= 1'b0;
        end else begin
            if (push) qt <= qt + 6'd1;
            if (out_valid & out_ready) out_valid <= 1'b0;
            if (go) begin
                case (kind)
                    K_ALU: begin
                        out_valid <= 1'b1;
                        out_dst <= xph == 2'd1 ? d1 : d0;
                        out_data <= res;
                        xph <= xph + 2'd1;
                    end
                    K_STEER: begin
                        out_valid <= 1'b1;
                        out_dst <= xb != 32'd0 ? d0 : d1;
                        out_data <= xa;
                    end
                    K_ST: if (nd != 2'd0) begin
                        out_valid <= 1'b1;
                        out_dst <= d0;
                        out_data <= 32'd0;
                    end
                    default: begin  // K_LD: issue, then one or two results
                        if (xph != 2'd0) begin
                            out_valid <= 1'b1;
                            out_dst <= xph == 2'd2 ? d1 : d0;
                            out_data <= xph == 2'd1 ? mem_rdata : xa;
                        end
                        if (xph == 2'd1) xa <= mem_rdata;
                        xph <= xph + 2'd1;
                    end
                endcase
            end
            if (pop) begin
                qh <= qh + 6'd1;
                xv <= 1'b1;
                xph <= 2'd0;
                xe <= tab[q[qh[4:0]]];
                xa <= op0[q[qh[4:0]]];
                xb <= op1[q[qh[4:0]]];
            end else if (done) xv <= 1'b0;
        end
    end
endmodule
