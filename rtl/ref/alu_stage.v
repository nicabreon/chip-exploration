// SPDX-License-Identifier: Apache-2.0
// The bare compute of one RV32I instruction, for the energy ledger of stage
// 6 (docs/comparison.md): the ALU of rtl/ref/rv32_core.v between an input
// and an output register, nothing else. What rv32_core spends beyond this
// per instruction is the cost of deciding (fetch, decode, register file,
// forwarding, pipeline, control).
module alu_stage (
    input  wire        clk,
    input  wire [3:0]  fn_in,
    input  wire [31:0] a_in,
    input  wire [31:0] b_in,
    output reg  [31:0] y
);
    reg [3:0]  fn;
    reg [31:0] a, b;
    wire [4:0] sh = b[4:0];
    reg [31:0] alu;
    always @(*) begin
        case (fn[2:0])
            3'b000: alu = fn[3] ? a - b : a + b;
            3'b001: alu = a << sh;
            3'b010: alu = {31'd0, $signed(a) < $signed(b)};
            3'b011: alu = {31'd0, a < b};
            3'b100: alu = a ^ b;
            3'b101: alu = fn[3] ? $signed($signed(a) >>> sh) : a >> sh;
            3'b110: alu = a | b;
            default: alu = a & b;
        endcase
    end
    always @(posedge clk) begin
        fn <= fn_in;
        a <= a_in;
        b <= b_in;
        y <= alu;
    end
endmodule
