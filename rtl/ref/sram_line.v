// SPDX-License-Identifier: Apache-2.0
// Behavioural single-port SRAM of WORDS lines, each W bits wide, with a
// write enable per byte and synchronous read. A read and a write of the same
// line in one cycle return the written bytes (write first). Not synthesised:
// tools that measure energy price its accesses separately (one bank access
// per 32-bit word touched), as for every SRAM in this repository.
module sram_line #(
    parameter WORDS = 256,
    parameter AW = 8,
    parameter W = 512
) (
    input  wire           clk,
    input  wire           re,
    input  wire [AW-1:0]  ra,
    output reg  [W-1:0]   rd,
    input  wire [W/8-1:0] wbe,
    input  wire [AW-1:0]  wa,
    input  wire [W-1:0]   wd
);
    reg [W-1:0] mem [0:WORDS-1];
    integer i;
    initial for (i = 0; i < WORDS; i = i + 1) mem[i] = {W{1'b0}};

    reg [W-1:0] mask, merged;
    always @(*) begin
        for (i = 0; i < W / 8; i = i + 1) mask[i * 8 +: 8] = {8{wbe[i]}};
        merged = (mem[wa] & ~mask) | (wd & mask);
    end

    always @(posedge clk) begin
        if (|wbe) mem[wa] <= merged;
        if (re) rd <= (|wbe && wa == ra) ? merged : mem[ra];
    end
endmodule
