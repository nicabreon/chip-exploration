// SPDX-License-Identifier: Apache-2.0
// Arithmetic units a cell could run, each with registered operands and a
// registered result, so that their energy is counted the same way as the
// router's (register in, logic, register out). One operation per cycle.
// The accumulators clear on a synchronous reset, as a real one must; add32
// has no state to clear and leaves rst unused.
//
// Measured by tools/measure-energy.sh.

// 32-bit integer add.
module add32 (
    input  wire        clk,
    input  wire        rst,
    input  wire [31:0] a,
    input  wire [31:0] b,
    output wire [31:0] y
);
    reg [31:0] ar, br, yr;
    always @(posedge clk) begin
        ar <= a;
        br <= b;
        yr <= ar + br;
    end
    assign y = yr;
endmodule

// INT8 multiply-accumulate into a 32-bit accumulator, the operation of AI
// inference. Only a[7:0] and b[7:0] are used.
module mac8 (
    input  wire        clk,
    input  wire        rst,
    input  wire [31:0] a,
    input  wire [31:0] b,
    output wire [31:0] y
);
    reg [7:0]  ar, br;
    reg [31:0] yr;
    always @(posedge clk) begin
        ar <= a[7:0];
        br <= b[7:0];
        if (rst) yr <= 32'd0;
        else     yr <= yr + $signed({{24{ar[7]}}, ar}) * $signed({{24{br[7]}}, br});
    end
    assign y = yr;
endmodule

// 32-bit integer multiply-accumulate (low 32 bits of the product).
module mac32 (
    input  wire        clk,
    input  wire        rst,
    input  wire [31:0] a,
    input  wire [31:0] b,
    output wire [31:0] y
);
    reg [31:0] ar, br, yr;
    always @(posedge clk) begin
        ar <= a;
        br <= b;
        if (rst) yr <= 32'd0;
        else     yr <= yr + ar * br;
    end
    assign y = yr;
endmodule
